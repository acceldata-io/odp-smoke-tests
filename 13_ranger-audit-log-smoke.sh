#!/usr/bin/env bash
#
# Smoke: validate Ranger audit log pipeline.
#
# Checks:
#   1) Ambari audit destination (Solr and/or HDFS) is configured
#   2) Ranger Admin access-audit API is readable
#   3) Audit store has records and the newest event is recent
#   4) Sample records contain required fields
#   5) Per enabled plugin repo, report audit counts
#   6) Optional HDFS audit directory listing when hdfs CLI is available
#
# Ranger base URL:
#   Set RANGER_BASE_URL to skip Ambari discovery, or reuse configs/ambari.env
#   discovery (same pattern as 11_ranger-plugin-connection-smoke.sh).
#
# Environment (optional):
#   AMBARI_CONFIG_FILE, AMBARI_BASE_URL, AMBARI_USER, AMBARI_PASSWORD, CLUSTER_NAME
#   RANGER_ENV_FILE / RANGER_CONFIG_FILE   default <script-dir>/configs/ranger.env
#   RANGER_PASSWORD_FILE                  if RANGER_PASSWORD unset, read first line
#   RANGER_BASE_URL                       skip Ambari when set (trailing slash ok)
#   RANGER_USER                           default admin
#   RANGER_PASSWORD                       required unless ranger.env / password file
#   RANGER_AUDIT_MAX_AGE_HOURS            default 24 - FAIL if newest audit is older
#   RANGER_AUDIT_MIN_TOTAL                default 1 - FAIL if total audits below this
#   RANGER_AUDIT_REQUIRE_PER_SERVICE      default 0 - if 1, FAIL when an enabled
#                                         plugin repo has zero audits
#   RANGER_AUDIT_PAGE_SIZE                default 5
#   CURL_EXTRA_OPTS                       e.g. -k for self-signed TLS
#
# Notes:
#   Ranger Admin hides KMS audits from a normal admin user. KMS is reported SKIP
#   unless the Ranger user is keyadmin / audit keyadmin.
#   Tag repos often have zero access audits; tag is SKIP for per-service counts.
#
# Usage:
#   edit configs/ranger.env   # set RANGER_PASSWORD / URL
#   ./13_ranger-audit-log-smoke.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AMBARI_CONFIG_FILE="${AMBARI_CONFIG_FILE:-${SCRIPT_DIR}/configs/ambari.env}"
RANGER_ENV_FILE="${RANGER_ENV_FILE:-${RANGER_CONFIG_FILE:-${SCRIPT_DIR}/configs/ranger.env}}"
RANGER_AUDIT_MAX_AGE_HOURS="${RANGER_AUDIT_MAX_AGE_HOURS:-24}"
RANGER_AUDIT_MIN_TOTAL="${RANGER_AUDIT_MIN_TOTAL:-1}"
RANGER_AUDIT_REQUIRE_PER_SERVICE="${RANGER_AUDIT_REQUIRE_PER_SERVICE:-0}"
RANGER_AUDIT_PAGE_SIZE="${RANGER_AUDIT_PAGE_SIZE:-5}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

strip_quotes() {
  local v="$1"
  if [[ ${#v} -ge 2 && ${v:0:1} == '"' && ${v: -1} == '"' ]]; then
    printf '%s' "${v:1:${#v}-2}"
  elif [[ ${#v} -ge 2 && ${v:0:1} == "'" && ${v: -1} == "'" ]]; then
    printf '%s' "${v:1:${#v}-2}"
  else
    printf '%s' "$v"
  fi
}

load_env_keys() {
  local f="$1" key val line
  [[ -f "$f" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    line="${line#export[[:space:]]}"
    [[ "$line" != *=* ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    key="${key#"${key%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="$(strip_quotes "$val")"
    case "$key" in
      AMBARI_BASE_URL) _cfg_AMBARI_BASE_URL="$val" ;;
      AMBARI_USER) _cfg_AMBARI_USER="$val" ;;
      AMBARI_PASSWORD) _cfg_AMBARI_PASSWORD="$val" ;;
      CLUSTER_NAME) _cfg_CLUSTER_NAME="$val" ;;
      RANGER_USER) _cfg_RANGER_USER="$val" ;;
      RANGER_PASSWORD) _cfg_RANGER_PASSWORD="$val" ;;
      RANGER_BASE_URL) _cfg_RANGER_BASE_URL="$val" ;;
    esac
  done <"$f"
  return 0
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

ambari_curl() {
  # shellcheck disable=SC2086
  curl -sS -f ${CURL_EXTRA_OPTS:-} -u "${AMBARI_USER}:${AMBARI_PASSWORD}" -H "X-Requested-By: ambari" "$@"
}

need_cmd curl
need_cmd python3

_cfg_RANGER_USER=""
_cfg_RANGER_PASSWORD=""
_cfg_RANGER_BASE_URL=""
_cfg_AMBARI_BASE_URL=""
_cfg_AMBARI_USER=""
_cfg_AMBARI_PASSWORD=""
_cfg_CLUSTER_NAME=""

load_env_keys "$RANGER_ENV_FILE" || true
if [[ -f "$AMBARI_CONFIG_FILE" ]]; then
  load_env_keys "$AMBARI_CONFIG_FILE" || die "failed to read $AMBARI_CONFIG_FILE"
fi

RANGER_USER="${RANGER_USER:-${_cfg_RANGER_USER:-admin}}"
RANGER_PASSWORD="${RANGER_PASSWORD:-${_cfg_RANGER_PASSWORD:-}}"
RANGER_BASE_URL="${RANGER_BASE_URL:-${_cfg_RANGER_BASE_URL:-}}"
AMBARI_BASE_URL="${AMBARI_BASE_URL:-${_cfg_AMBARI_BASE_URL:-http://127.0.0.1:8080}}"
AMBARI_USER="${AMBARI_USER:-${_cfg_AMBARI_USER:-}}"
AMBARI_PASSWORD="${AMBARI_PASSWORD:-${_cfg_AMBARI_PASSWORD:-}}"
CLUSTER_NAME="${CLUSTER_NAME:-${_cfg_CLUSTER_NAME:-}}"

if [[ -z "${RANGER_PASSWORD:-}" && -n "${RANGER_PASSWORD_FILE:-}" ]]; then
  [[ -r "$RANGER_PASSWORD_FILE" ]] || die "RANGER_PASSWORD_FILE not readable: $RANGER_PASSWORD_FILE"
  RANGER_PASSWORD="$(head -n 1 "$RANGER_PASSWORD_FILE" | tr -d '\r')"
fi
[[ -n "${RANGER_PASSWORD:-}" ]] || die "Ranger password missing. Export RANGER_PASSWORD, set RANGER_PASSWORD_FILE, or edit ${RANGER_ENV_FILE}."

if [[ -z "${RANGER_BASE_URL:-}" ]]; then
  [[ -n "$AMBARI_USER" && -n "$AMBARI_PASSWORD" ]] || die "Ambari credentials required when RANGER_BASE_URL is unset."
fi

cluster=""
if [[ -n "${CLUSTER_NAME:-}" ]]; then
  cluster="$CLUSTER_NAME"
elif [[ -n "${AMBARI_USER:-}" && -n "${AMBARI_PASSWORD:-}" ]]; then
  clusters_url="${AMBARI_BASE_URL%/}/api/v1/clusters/"
  json="$(ambari_curl "$clusters_url")" || {
    if [[ -z "${RANGER_BASE_URL:-}" ]]; then
      die "failed to GET $clusters_url"
    fi
    json=""
  }
  if [[ -n "$json" ]]; then
    cluster="$(
      printf '%s\n' "$json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
items = data.get('items') or []
if not items:
    sys.exit('no clusters in Ambari response')
name = (items[0].get('Clusters') or {}).get('cluster_name')
if not name:
    sys.exit('could not parse cluster_name from Ambari response')
print(name)
"
    )" || cluster=""
  fi
fi

discover_ranger_base_url() {
  CURL_EXTRA_OPTS="${CURL_EXTRA_OPTS:-}" \
    AMBARI_USER="$AMBARI_USER" AMBARI_PASSWORD="$AMBARI_PASSWORD" python3 - "$AMBARI_BASE_URL" "$cluster" <<'PY'
import json, os, shlex, subprocess, sys, urllib.parse
from urllib.parse import urlparse

def curl_extra():
    raw = os.environ.get("CURL_EXTRA_OPTS", "").strip()
    return shlex.split(raw) if raw else []

def curl_json(url):
    user, pw = os.environ["AMBARI_USER"], os.environ["AMBARI_PASSWORD"]
    cmd = ["curl", "-sS", "-f", "-u", f"{user}:{pw}", "-H", "X-Requested-By: ambari"] + curl_extra() + [url]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr or r.stdout or "curl failed\n")
        sys.exit(r.returncode)
    return json.loads(r.stdout)

ambari, cluster = sys.argv[1].rstrip("/"), sys.argv[2]
qc = urllib.parse.quote(cluster, safe="")
url = f"{ambari}/api/v1/clusters/{qc}?fields=Clusters/desired_configs"
j = curl_json(url)
dc = (j.get("Clusters") or {}).get("desired_configs") or {}
ra = dc.get("ranger-admin-site") or {}
tag = ra.get("tag")
props = {}
if tag:
    u2 = f"{ambari}/api/v1/clusters/{qc}/configurations?type=ranger-admin-site&tag={urllib.parse.quote(tag)}"
    j2 = curl_json(u2)
    items = j2.get("items") or []
    if items:
        props = items[0].get("properties") or {}
pm = (props.get("policymgr_external_url") or "").strip()
if pm:
    raw = pm if "://" in pm else "http://" + pm
    p = urlparse(raw)
    if p.scheme and p.netloc:
        print(f"{p.scheme}://{p.netloc}".rstrip("/"))
        sys.exit(0)
    hostport = pm.split("/")[0]
    if hostport and ":" in hostport:
        print(f"http://{hostport}".rstrip("/"))
        sys.exit(0)

port = (props.get("ranger.service.http.port") or "6080").strip()
hc_url = (
    f"{ambari}/api/v1/clusters/{qc}/host_components"
    f"?HostRoles/component_name=RANGER_ADMIN&fields=HostRoles/host_name,HostRoles/public_host_name"
)
hj = curl_json(hc_url)
items = hj.get("items") or []
host = None
for it in items:
    hr = it.get("HostRoles") or {}
    host = hr.get("public_host_name") or hr.get("host_name")
    if host:
        break
if not host:
    sys.stderr.write("No RANGER_ADMIN host in Ambari; set RANGER_BASE_URL\n")
    sys.exit(2)
print(f"http://{host}:{port}".rstrip("/"))
PY
}

if [[ -n "${RANGER_BASE_URL:-}" ]]; then
  ranger_base="${RANGER_BASE_URL%/}"
else
  [[ -n "$cluster" ]] || die "Could not discover cluster name; set CLUSTER_NAME or RANGER_BASE_URL."
  ranger_base="$(discover_ranger_base_url)" || die "Could not discover Ranger from Ambari; set RANGER_BASE_URL."
fi

echo "---- Ranger audit log smoke ----"
echo "    Ranger base URL: ${ranger_base}"
echo "    Ranger user: ${RANGER_USER}"
echo "    Cluster: ${cluster:-unknown}"
echo "    Max age hours: ${RANGER_AUDIT_MAX_AGE_HOURS}"

export RANGER_USER RANGER_PASSWORD
export RANGER_AUDIT_MAX_AGE_HOURS RANGER_AUDIT_MIN_TOTAL
export RANGER_AUDIT_REQUIRE_PER_SERVICE RANGER_AUDIT_PAGE_SIZE
export AMBARI_BASE_URL AMBARI_USER AMBARI_PASSWORD
export CLUSTER_NAME="$cluster"
export CURL_EXTRA_OPTS="${CURL_EXTRA_OPTS:-}"

PYTHONUNBUFFERED=1 python3 - "$ranger_base" <<'PY'
import json, os, shlex, subprocess, sys, time, base64, urllib.parse
from datetime import datetime, timezone

ranger_base = sys.argv[1].rstrip("/")
user = os.environ["RANGER_USER"]
password = os.environ["RANGER_PASSWORD"]
max_age_hours = float(os.environ.get("RANGER_AUDIT_MAX_AGE_HOURS", "24"))
min_total = int(os.environ.get("RANGER_AUDIT_MIN_TOTAL", "1"))
require_per_service = os.environ.get("RANGER_AUDIT_REQUIRE_PER_SERVICE", "0") == "1"
page_size = int(os.environ.get("RANGER_AUDIT_PAGE_SIZE", "5"))
ambari_base = (os.environ.get("AMBARI_BASE_URL") or "").rstrip("/")
ambari_user = os.environ.get("AMBARI_USER") or ""
ambari_password = os.environ.get("AMBARI_PASSWORD") or ""
cluster_name = os.environ.get("CLUSTER_NAME") or ""
curl_extra = shlex.split(os.environ.get("CURL_EXTRA_OPTS", "").strip() or "")
auth = "Basic " + base64.b64encode(("%s:%s" % (user, password)).encode()).decode()

results = []

def add(name, state, msg):
    results.append((name, state, msg))
    print("    %s %s %s" % (state, name, msg))

def http_json(url, ambari=False):
    cmd = ["curl", "-sS", "-w", "\n%{http_code}", "-u"]
    if ambari:
        cmd.append("%s:%s" % (ambari_user, ambari_password))
        cmd += ["-H", "X-Requested-By: ambari"]
    else:
        cmd.append("%s:%s" % (user, password))
        cmd += ["-H", "Accept: application/json"]
    cmd += curl_extra
    cmd.append(url)
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode != 0 and not out.strip():
        raise RuntimeError(r.stderr.decode("utf-8", "replace") or "curl failed")
    lines = out.rsplit("\n", 1)
    raw, code_s = (lines[0], lines[1]) if len(lines) == 2 else (out, "0")
    try:
        code = int(code_s.strip() or "0")
    except ValueError:
        code = 0
        raw = out
    try:
        body = json.loads(raw) if raw.strip() else {}
    except Exception:
        body = {"raw": raw[:800]}
    return code, body

def parse_event_time(val):
    if not val:
        return None
    text = str(val).strip()
    for fmt in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S.%fZ"):
        try:
            return datetime.strptime(text, fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            continue
    return None

print("---- audit destination ----")
solr_dest = hdfs_dest = None
hdfs_dir = ""
if ambari_base and ambari_user and ambari_password and cluster_name:
    try:
        qc = urllib.parse.quote(cluster_name, safe="")
        code, desired = http_json(ambari_base + "/api/v1/clusters/%s?fields=Clusters/desired_configs" % qc, ambari=True)
        if code != 200:
            add("ambari-audit-config", "FAIL", "failed to read desired_configs HTTP=%s" % code)
        else:
            tags = ((desired.get("Clusters") or {}).get("desired_configs") or {})

            def props(cfg_type):
                tag = ((tags.get(cfg_type) or {}).get("tag") or "").strip()
                if not tag:
                    return {}
                u = ambari_base + "/api/v1/clusters/%s/configurations?type=%s&tag=%s" % (
                    qc, urllib.parse.quote(cfg_type, safe=""), urllib.parse.quote(tag, safe=""))
                c, body = http_json(u, ambari=True)
                items = body.get("items") or []
                return (items[0].get("properties") if items else {}) or {}

            env = props("ranger-env")
            admin = props("ranger-admin-site")
            solr_dest = str(env.get("xasecure.audit.destination.solr") or "").strip().lower()
            hdfs_dest = str(env.get("xasecure.audit.destination.hdfs") or "").strip().lower()
            hdfs_dir = (env.get("xasecure.audit.destination.hdfs.dir") or "").strip()
            source = (admin.get("ranger.audit.source.type") or "").strip()
            print("    solr=%s hdfs=%s source=%s" % (solr_dest or "unset", hdfs_dest or "unset", source or "unset"))
            if solr_dest in ("true", "yes", "1") or hdfs_dest in ("true", "yes", "1"):
                add("audit-destination", "PASS", "solr=%s hdfs=%s" % (solr_dest, hdfs_dest))
            else:
                add("audit-destination", "FAIL", "neither Solr nor HDFS audit destination is enabled")
            if solr_dest in ("true", "yes", "1"):
                zk = (admin.get("ranger.audit.solr.zookeepers") or "").strip()
                urls = (admin.get("ranger.audit.solr.urls") or "").strip()
                if zk or urls:
                    add("solr-audit-target", "PASS", "zk=%s urls=%s" % (zk or "-", urls or "-"))
                else:
                    add("solr-audit-target", "FAIL", "Solr audit enabled but zookeepers/urls empty")
    except Exception as e:
        add("ambari-audit-config", "SKIP", "Ambari audit config unavailable: %s" % e)
else:
    add("ambari-audit-config", "SKIP", "Ambari context missing; checking Ranger audit API only")

print("---- Ranger access audit API ----")
q = urllib.parse.urlencode({"pageSize": page_size, "startIndex": 0})
code, data = http_json(ranger_base + "/service/assets/accessAudit?" + q)
if code != 200 or not isinstance(data, dict):
    add("audit-api", "FAIL", "GET /service/assets/accessAudit HTTP=%s body=%s" % (code, data))
    audits = []
    total = 0
else:
    audits = data.get("vXAccessAudits") or []
    total = int(data.get("totalCount") or 0)
    add("audit-api", "PASS", "HTTP=200 totalCount=%s resultSize=%s" % (total, data.get("resultSize")))

if total < min_total:
    add("audit-total", "FAIL", "totalCount=%s below RANGER_AUDIT_MIN_TOTAL=%s" % (total, min_total))
else:
    add("audit-total", "PASS", "totalCount=%s" % total)

latest = None
required = ("repoName", "requestUser", "resourcePath", "eventTime", "accessResult")
missing_fields = []
for rec in audits:
    ts = parse_event_time(rec.get("eventTime"))
    if ts and (latest is None or ts > latest):
        latest = ts
    for field in required:
        if rec.get(field) in (None, ""):
            missing_fields.append(field)
if audits and missing_fields:
    add("audit-fields", "FAIL", "sample records missing %s" % ",".join(sorted(set(missing_fields))))
elif audits:
    sample = audits[0]
    add("audit-fields", "PASS", "repo=%s user=%s resource=%s time=%s" % (
        sample.get("repoName"), sample.get("requestUser"), sample.get("resourcePath"), sample.get("eventTime")))
else:
    add("audit-fields", "FAIL", "no sample audit records returned")

if latest is None:
    add("audit-freshness", "FAIL", "could not parse latest audit eventTime")
else:
    age_hours = (datetime.now(timezone.utc) - latest).total_seconds() / 3600.0
    if age_hours <= max_age_hours:
        add("audit-freshness", "PASS", "latest=%s age_hours=%.2f" % (latest.strftime("%Y-%m-%dT%H:%M:%SZ"), age_hours))
    else:
        add("audit-freshness", "FAIL", "latest=%s age_hours=%.2f exceeds %s" % (
            latest.strftime("%Y-%m-%dT%H:%M:%SZ"), age_hours, max_age_hours))

print("---- per-service audit counts ----")
code, svcs = http_json(ranger_base + "/service/public/v2/api/service")
if code != 200 or not isinstance(svcs, list):
    add("audit-service-list", "FAIL", "failed to list Ranger services HTTP=%s" % code)
    svcs = []
else:
    add("audit-service-list", "PASS", "found %d Ranger service(s)" % len(svcs))

for svc in svcs:
    name = svc.get("name") or "?"
    typ = (svc.get("type") or "?").lower()
    enabled = bool(svc.get("isEnabled"))
    if not enabled:
        add("audit-" + name, "SKIP", "service disabled")
        continue
    if typ in ("tag", "kms"):
        add("audit-" + name, "SKIP", "type=%s audits not required for this smoke user/type" % typ)
        continue
    sq = urllib.parse.urlencode({"repoName": name, "pageSize": 1})
    c, body = http_json(ranger_base + "/service/assets/accessAudit?" + sq)
    if c != 200 or not isinstance(body, dict):
        add("audit-" + name, "FAIL", "audit query failed HTTP=%s" % c)
        continue
    count = int(body.get("totalCount") or 0)
    recs = body.get("vXAccessAudits") or []
    latest_svc = recs[0].get("eventTime") if recs else ""
    if count > 0:
        add("audit-" + name, "PASS", "type=%s total=%s latest=%s" % (typ, count, latest_svc or "-"))
    elif require_per_service:
        add("audit-" + name, "FAIL", "type=%s total=0" % typ)
    else:
        add("audit-" + name, "SKIP", "type=%s total=0 (set RANGER_AUDIT_REQUIRE_PER_SERVICE=1 to fail)" % typ)

print("---- HDFS audit directory ----")
if hdfs_dest in ("true", "yes", "1") and hdfs_dir:
    hdfs_bin = None
    for cand in ("hdfs", "/usr/bin/hdfs", "/usr/odp/current/hadoop-client/bin/hdfs"):
        if cand == "hdfs":
            from shutil import which
            if which("hdfs"):
                hdfs_bin = "hdfs"
                break
        elif os.path.exists(cand):
            hdfs_bin = cand
            break
    if not hdfs_bin:
        add("hdfs-audit-dir", "SKIP", "hdfs CLI not available; dir=%s" % hdfs_dir)
    else:
        r = subprocess.run([hdfs_bin, "dfs", "-ls", hdfs_dir], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if r.returncode == 0:
            lines = [ln for ln in r.stdout.decode("utf-8", "replace").splitlines() if ln.strip()]
            add("hdfs-audit-dir", "PASS", "listed %s entries under %s" % (max(0, len(lines) - 1), hdfs_dir))
        else:
            err = (r.stderr or r.stdout).decode("utf-8", "replace").replace("\n", " ").strip()
            add("hdfs-audit-dir", "FAIL", "hdfs dfs -ls %s failed: %s" % (hdfs_dir, err[:180]))
elif hdfs_dest in ("true", "yes", "1"):
    add("hdfs-audit-dir", "FAIL", "HDFS audit enabled but destination dir empty")
else:
    add("hdfs-audit-dir", "SKIP", "HDFS audit destination disabled or unknown")

print("==== SUMMARY ====")
pass_n = fail_n = skip_n = 0
width = max([len(r[0]) for r in results] + [4])
for name, state, msg in results:
    if state == "PASS":
        pass_n += 1
    elif state == "FAIL":
        fail_n += 1
    else:
        skip_n += 1
    print("%-6s  %-*s  %s" % (state, width, name, msg))

print("---- totals: PASS=%d FAIL=%d SKIP=%d ----" % (pass_n, fail_n, skip_n))
if fail_n:
    print("ERROR: one or more Ranger audit log checks FAILED", file=sys.stderr)
    sys.exit(1)
print("OK: Ranger audit log smoke finished.")
PY
