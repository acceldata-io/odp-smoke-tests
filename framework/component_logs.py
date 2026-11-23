"""Fetch the end of a component's own log from its host, so a failed health check shows WHY it failed.

Where each component logs comes from this repo's lib/cluster_log_verify.py (LOG_SPECS / resolve_log_spec),
so there is one shared component -> log-path mapping.
"""
import importlib.util
import shlex
from pathlib import Path
from typing import List, Optional, Tuple

from framework.config import Settings
from framework.remote import ssh

_LIB = Path(__file__).resolve().parent.parent / "lib" / "cluster_log_verify.py"
_module = None

# Newest matching *.log and newest *.out/*.err: last N lines of each + recent ERROR/FATAL/Exception lines.
_PROBE = r'''
set -f  # no globbing: '*.log' patterns go to find literally
IFS=',' read -r -a D <<< "$1"; IFS=',' read -r -a P <<< "$2"; IFS=',' read -r -a NG <<< "$3"; N="$4"
match() { local b; b="$(basename "$1")"; local ok=0
  for p in "${P[@]}"; do [ -n "$p" ] && case "$1" in *"$p"*) ok=1; break;; esac; done
  [ "$ok" = 1 ] || return 1
  for n in "${NG[@]}"; do [ -n "$n" ] && case "$b" in *"$n"*) return 1;; esac; done; return 0; }
list() { for d in "${D[@]}"; do [ -d "$d" ] && find "$d" -maxdepth 4 -type f \( $1 \) -printf '%T@ %p\n' 2>/dev/null; done \
         | sort -rn | cut -d' ' -f2- | while IFS= read -r f; do match "$f" && echo "$f"; done | head -1; }
LOG="$(list "-name *.log")"; OUT="$(list "-name *.out -o -name *.err")"
[ -z "$LOG$OUT" ] && { echo "(no matching log files in ${D[*]})"; exit 0; }
if [ -n "$LOG" ]; then
  echo "##ERRORS## $LOG"; tail -n 3000 "$LOG" | grep -E 'ERROR|FATAL|Exception|Caused by' | tail -n 15
fi
for f in $LOG $OUT; do
  echo "===== $f (last modified $(date -r "$f" '+%Y-%m-%d %H:%M:%S')) ====="; tail -n "$N" "$f"
done
'''


def _spec_module():
    global _module
    if _module is None:
        spec = importlib.util.spec_from_file_location("cluster_log_verify", str(_LIB))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _module = mod
    return _module


def log_spec(service: str, component: str) -> Tuple[List[str], List[str], List[str]]:
    try:
        return _spec_module().resolve_log_spec(service, component)
    except Exception:  # lib missing or changed: fall back to /var/log/<service>
        return ([f"/var/log/{service.lower()}"], [component.lower().split("_")[-1]], [])


def fetch(settings: Settings, ip: str, service: str, component: str, lines: int = 80) -> Tuple[str, List[str]]:
    """Returns (full text for an attachment, up to 5 recent error lines for the failure message)."""
    dirs, pos, neg = log_spec(service, component)
    args = " ".join(shlex.quote(a) for a in (",".join(dirs), ",".join(pos), ",".join(neg), str(lines)))
    cmd = f"sudo -n bash -c {shlex.quote(_PROBE)} _ {args}"
    try:
        r = ssh(settings, ip, cmd, timeout=60)
    except Exception as e:
        return f"(could not read logs on {ip}: {e})", []
    text = r.stdout if r.stdout.strip() else f"(could not read logs on {ip}: {r.stderr.strip()[:300]})"
    errors: List[str] = []
    in_errors = False
    for line in text.splitlines():
        if line.startswith("##ERRORS##"):
            in_errors = True
            continue
        if line.startswith("====="):
            in_errors = False
        elif in_errors and line.strip():
            errors.append(line.strip()[:240])
    return text.replace("##ERRORS## ", "----- recent ERROR/FATAL/Exception lines in "), errors[-5:]


def ip_of(settings: Settings, discovery: dict, host_name: str) -> Optional[str]:
    from framework.remote import ip_for_ambari_host
    host = next((h for h in discovery["hosts"] if h["host_name"] == host_name), None)
    return ip_for_ambari_host(settings, host) if host else None
