#!/usr/bin/env bash
#
# Smoke: Trino Gateway on ODP (Ambari service TRINO_GATEWAY).
#
# Steps:
#   0) Optional setups/setup-trino-gateway.sh (TRINO_GATEWAY_RUN_SETUP=1)
#   1) Ambari discovery of TRINO_GATEWAY host(s), HTTP/HTTPS port, SSL flag
#   2) Ambari TRINO_GATEWAY service STARTED
#   3) GET /trino-gateway/livez (liveness, HTTP 200)
#   4) GET /trino-gateway/readyz (readiness, HTTP 200; 503 -> SKIPPED)
#   5) GET / (gateway UI root, HTTP 200/302/401)
#
# Environment (optional):
#   AMBARI_CONFIG_FILE, AMBARI_BASE_URL, AMBARI_USER, AMBARI_PASSWORD, CLUSTER_NAME
#   TRINO_GATEWAY_ENV_FILE default <script-dir>/configs/trino-gateway.env
#   TRINO_GATEWAY_URL / TRINO_GATEWAY_HOST / TRINO_GATEWAY_HTTP_PORT
#   TRINO_GATEWAY_RUN_SETUP  default 0
#   TRINO_GATEWAY_SKIP_KINIT  default 1 (set 0 for HTTPS + Kerberos SPNEGO)
#   TRINO_GATEWAY_KEYTAB  default /etc/security/keytabs/trino-gateway.service.keytab
#   TRINO_GATEWAY_PRINCIPAL  default HTTP/<gateway-host>@<realm>
#   TRINO_GATEWAY_SKIP_READYZ  default 0
#   TRINO_GATEWAY_SKIP_UI  default 0
#   CURL_EXTRA_OPTS  e.g. -k for self-signed HTTPS
#
# Usage:
#   ./trino-gateway-sample-smoke.sh
#   TRINO_GATEWAY_RUN_SETUP=1 SSH_KEY=$HOME/Downloads/usdc.pem ./trino-gateway-sample-smoke.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AMBARI_CONFIG_FILE="${AMBARI_CONFIG_FILE:-${SCRIPT_DIR}/configs/ambari.env}"
TRINO_GATEWAY_ENV_FILE="${TRINO_GATEWAY_ENV_FILE:-${SCRIPT_DIR}/configs/trino-gateway.env}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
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

load_env_file() {
  local f="$1" key val line
  [[ -f "$f" ]] || return 0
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
      TRINO_GATEWAY_*|SSH_*|CURL_EXTRA_OPTS)
        [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$val"
        ;;
    esac
  done <"$f"
}

pass() { echo "[PASS] $*"; PASS_N=$((PASS_N + 1)); }
fail() { echo "[FAIL] $*"; FAIL_N=$((FAIL_N + 1)); }
skip() { echo "[SKIPPED] $*"; SKIP_N=$((SKIP_N + 1)); }
info() { echo "[INFO] $*"; }

need_cmd curl
need_cmd python3

PASS_N=0
FAIL_N=0
SKIP_N=0

_cfg_AMBARI_BASE_URL=""
_cfg_AMBARI_USER=""
_cfg_AMBARI_PASSWORD=""
load_env_file "$TRINO_GATEWAY_ENV_FILE"
[[ -f "$AMBARI_CONFIG_FILE" ]] && load_env_file "$AMBARI_CONFIG_FILE"

AMBARI_BASE_URL="${AMBARI_BASE_URL:-${_cfg_AMBARI_BASE_URL:-http://127.0.0.1:8080}}"
AMBARI_USER="${AMBARI_USER:-${_cfg_AMBARI_USER:-admin}}"
AMBARI_PASSWORD="${AMBARI_PASSWORD:-${_cfg_AMBARI_PASSWORD:-admin}}"
CLUSTER_NAME="${CLUSTER_NAME:-}"
TRINO_GATEWAY_RUN_SETUP="${TRINO_GATEWAY_RUN_SETUP:-0}"
TRINO_GATEWAY_SKIP_KINIT="${TRINO_GATEWAY_SKIP_KINIT:-1}"
TRINO_GATEWAY_SKIP_READYZ="${TRINO_GATEWAY_SKIP_READYZ:-0}"
TRINO_GATEWAY_SKIP_UI="${TRINO_GATEWAY_SKIP_UI:-0}"
CURL_EXTRA_OPTS="${CURL_EXTRA_OPTS:-}"

if [[ "$TRINO_GATEWAY_RUN_SETUP" == "1" ]]; then
  info "running setups/setup-trino-gateway.sh"
  SSH_KEY="${SSH_KEY:-${HOME}/Downloads/usdc.pem}" \
    SSH_USER="${SSH_USER:-acceldata}" \
    AMBARI_BASE_URL="$AMBARI_BASE_URL" \
    AMBARI_USER="$AMBARI_USER" \
    AMBARI_PASSWORD="$AMBARI_PASSWORD" \
    CLUSTER_NAME="${CLUSTER_NAME:-}" \
    "${SCRIPT_DIR}/setups/setup-trino-gateway.sh" || die "setup-trino-gateway.sh failed"
fi

ambari_json() {
  local method="$1" path="$2"
  python3 - "$AMBARI_BASE_URL" "$AMBARI_USER" "$AMBARI_PASSWORD" "$method" "$path" <<'PY'
import sys, urllib.request, base64
base, user, pw, method, path = sys.argv[1:6]
url = base.rstrip("/") + path
req = urllib.request.Request(url, method=method)
req.add_header("Authorization", "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode())
req.add_header("X-Requested-By", "ambari")
with urllib.request.urlopen(req, timeout=90) as resp:
    print(resp.read().decode())
PY
}

if [[ -z "$CLUSTER_NAME" ]]; then
  CLUSTER_NAME="$(ambari_json GET "/api/v1/clusters/" | python3 -c '
import json,sys
items=json.load(sys.stdin).get("items") or []
print((items[0].get("Clusters") or {}).get("cluster_name") or "")
')"
fi
[[ -n "$CLUSTER_NAME" ]] || die "CLUSTER_NAME required"

DISC="$(python3 - "$AMBARI_BASE_URL" "$AMBARI_USER" "$AMBARI_PASSWORD" "$CLUSTER_NAME" <<'PY'
import json, sys, urllib.request, base64, urllib.parse
base, user, pw, cluster = sys.argv[1:5]
auth = base64.b64encode(f"{user}:{pw}".encode()).decode()

def get(path):
    r = urllib.request.Request(base.rstrip("/") + path)
    r.add_header("Authorization", "Basic " + auth)
    with urllib.request.urlopen(r, timeout=90) as resp:
        return json.loads(resp.read())

qc = urllib.parse.quote(cluster, safe="")
try:
    svc = get(f"/api/v1/clusters/{qc}/services/TRINO_GATEWAY?fields=ServiceInfo/state")
    print("service_state=%s" % ((svc.get("ServiceInfo") or {}).get("state") or ""))
except Exception:
    print("service_state=")

dc = get(f"/api/v1/clusters/{qc}?fields=Clusters/desired_configs")["Clusters"]["desired_configs"]

def props(ctype):
    meta = dc.get(ctype) or {}
    tag = meta.get("tag")
    if not tag:
        return {}
    items = get(
        f"/api/v1/clusters/{qc}/configurations?type={urllib.parse.quote(ctype)}&tag={urllib.parse.quote(tag)}"
    ).get("items") or []
    return (items[0].get("properties") or {}) if items else {}

gcfg = props("trino-gateway-config")
gssl = props("trino-gateway-ssl")
genv = props("trino-gateway-env")
kenv = props("kerberos-env")

http_port = (gcfg.get("http_port") or "9105").strip()
https_port = (gcfg.get("https_port") or "9104").strip()
ssl_enabled = str(gssl.get("ssl_enabled") or "false").lower()
realm = (kenv.get("realm") or "ADSRE.COM").strip()
keytab = (genv.get("trino-gateway.kerberos.keytab") or "/etc/security/keytabs/trino-gateway.service.keytab").strip()
principal = (genv.get("trino-gateway.kerberos.principal") or "HTTP/trino-gateway@ADSRE.COM").strip()
jdbc_url = (gcfg.get("datastore.jdbc_url") or "").strip()

print("http_port=%s" % http_port)
print("https_port=%s" % https_port)
print("ssl_enabled=%s" % ssl_enabled)
print("realm=%s" % realm)
print("keytab=%s" % keytab)
print("principal=%s" % principal)
print("jdbc_url=%s" % jdbc_url)

hosts_info = {
    (h["Hosts"]["host_name"]): (h["Hosts"].get("ip") or h["Hosts"]["host_name"])
    for h in get(f"/api/v1/clusters/{qc}/hosts?fields=Hosts/host_name,Hosts/ip").get("items") or []
}
hc = get(
    f"/api/v1/clusters/{qc}/host_components"
    f"?HostRoles/component_name=TRINO_GATEWAY"
    f"&fields=HostRoles/host_name,HostRoles/public_host_name,HostRoles/state"
)
for it in hc.get("items") or []:
    hr = it.get("HostRoles") or {}
    host = hr.get("public_host_name") or hr.get("host_name") or ""
    if not host:
        continue
    ip = hosts_info.get(hr.get("host_name") or host, host)
    print("host=%s|%s|%s" % (host, hr.get("state") or "", ip))
PY
)"

SERVICE_STATE=""
HTTP_PORT="9105"
HTTPS_PORT="9104"
SSL_ENABLED="false"
REALM="ADSRE.COM"
DISC_KEYTAB="/etc/security/keytabs/trino-gateway.service.keytab"
DISC_PRINCIPAL="HTTP/trino-gateway@ADSRE.COM"
DISC_JDBC=""
HOSTS=()
while IFS='=' read -r k v; do
  case "$k" in
    service_state) SERVICE_STATE="$v" ;;
    http_port) HTTP_PORT="$v" ;;
    https_port) HTTPS_PORT="$v" ;;
    ssl_enabled) SSL_ENABLED="$v" ;;
    realm) REALM="$v" ;;
    keytab) DISC_KEYTAB="$v" ;;
    principal) DISC_PRINCIPAL="$v" ;;
    jdbc_url) DISC_JDBC="$v" ;;
    host) HOSTS+=("$v") ;;
  esac
done <<< "$DISC"

HTTP_PORT="${TRINO_GATEWAY_HTTP_PORT:-$HTTP_PORT}"
HTTPS_PORT="${TRINO_GATEWAY_HTTPS_PORT:-$HTTPS_PORT}"

if [[ "$(printf '%s' "$SSL_ENABLED" | tr '[:upper:]' '[:lower:]')" == "true" ]]; then
  GW_SCHEME="https"
  GW_PORT="$HTTPS_PORT"
else
  GW_SCHEME="http"
  GW_PORT="$HTTP_PORT"
fi

GW_CURL_AUTH=""
if [[ "$GW_SCHEME" == "https" ]]; then
  GW_CURL_AUTH="--negotiate -u :"
  CURL_EXTRA_OPTS="${CURL_EXTRA_OPTS:--k}"
fi

echo "---- Trino Gateway smoke ----"
echo "    Ambari: ${AMBARI_BASE_URL} cluster=${CLUSTER_NAME}"
echo "    service=${SERVICE_STATE:-unknown} ssl=${SSL_ENABLED} port=${GW_PORT}"
echo "    jdbc=${DISC_JDBC:-<unset>}"

if [[ "$SERVICE_STATE" == "STARTED" ]]; then
  pass "Ambari TRINO_GATEWAY service STARTED"
else
  fail "Ambari TRINO_GATEWAY service state=${SERVICE_STATE:-unknown} (want STARTED)"
fi

if (( ${#HOSTS[@]} == 0 )); then
  die "no TRINO_GATEWAY host_components in Ambari; set TRINO_GATEWAY_URL"
fi

if [[ "$TRINO_GATEWAY_SKIP_KINIT" != "1" && "$GW_SCHEME" == "https" ]]; then
  keytab="${TRINO_GATEWAY_KEYTAB:-$DISC_KEYTAB}"
  gw_host="${TRINO_GATEWAY_HOST:-${HOSTS[0]%%|*}}"
  principal="${TRINO_GATEWAY_PRINCIPAL:-$DISC_PRINCIPAL}"
  principal="${principal/_HOST/$gw_host}"
  if [[ -r "$keytab" ]]; then
    need_cmd kinit
    info "kinit ${principal}"
    kinit -kt "$keytab" "$principal" || die "kinit failed for ${principal}"
  else
    skip "kinit (${keytab} not readable on this host)"
  fi
fi

probe_url() {
  local url="$1" label="$2" expect="$3"
  local body code
  body="$(mktemp)"
  if [[ -n "$CURL_EXTRA_OPTS" ]]; then
    # shellcheck disable=SC2086
    code="$(curl -sS -o "$body" -w '%{http_code}' ${CURL_EXTRA_OPTS} $GW_CURL_AUTH --max-time 20 "$url" || true)"
  else
    code="$(curl -sS -o "$body" -w '%{http_code}' $GW_CURL_AUTH --max-time 20 "$url" || true)"
  fi
  info "${label} HTTP ${code:-000} @ ${url}"
  case "$expect" in
    200)
      if [[ "$code" == "200" ]]; then
        pass "$label"
      else
        fail "$label HTTP ${code:-000}"
      fi
      ;;
    readyz)
      if [[ "$code" == "200" ]]; then
        pass "$label"
      elif [[ "$code" == "503" ]]; then
        skip "$label HTTP 503 (DB init or backend Trino clusters not ready)"
      else
        fail "$label HTTP ${code:-000}"
      fi
      ;;
    ui)
      case "$code" in
        200|302|303|401|403)
          pass "$label HTTP ${code}"
          ;;
        *)
          fail "$label HTTP ${code:-000}"
          ;;
      esac
      ;;
    *)
      fail "$label unexpected expect=${expect}"
      ;;
  esac
  rm -f "$body"
}

for row in "${HOSTS[@]}"; do
  IFS='|' read -r host state ip <<<"$row"
  echo "    host ${host} state=${state} ip=${ip}"

  if [[ "$state" == "STARTED" ]]; then
    pass "TRINO_GATEWAY ${host} Ambari STARTED"
  else
    fail "TRINO_GATEWAY ${host} Ambari state=${state}"
  fi

  if [[ -n "${TRINO_GATEWAY_URL:-}" ]]; then
    base="${TRINO_GATEWAY_URL%/}"
  else
    base="${GW_SCHEME}://${ip}:${GW_PORT}"
  fi

  probe_url "${base}/trino-gateway/livez" "${host} /trino-gateway/livez" 200

  if [[ "$TRINO_GATEWAY_SKIP_READYZ" == "1" ]]; then
    skip "${host} /trino-gateway/readyz"
  else
    probe_url "${base}/trino-gateway/readyz" "${host} /trino-gateway/readyz" readyz
  fi

  if [[ "$TRINO_GATEWAY_SKIP_UI" == "1" ]]; then
    skip "${host} UI /"
  else
    probe_url "${base}/" "${host} UI /" ui
  fi
done

echo "---- summary PASS=${PASS_N} FAIL=${FAIL_N} SKIPPED=${SKIP_N} ----"
[[ "$FAIL_N" -eq 0 ]] || exit 1
echo "OK: Trino Gateway smoke passed"
