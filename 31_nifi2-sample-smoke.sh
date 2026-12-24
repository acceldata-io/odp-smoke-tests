#!/usr/bin/env bash
#
# Quick smoke for Apache NiFi 2 (Ambari service NIFI2, ODP nifi-2.7.2 mpack).
# Wraps 22_nifi-sample-smoke.sh with NiFi 2 Ambari discovery defaults.
#
# Usage:
#   ./nifi2-sample-smoke.sh
#   NIFI_SKIP_WRITE=1 ./nifi2-sample-smoke.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export NIFI_AMBARI_SERVICE=NIFI2
export NIFI_MASTER_COMPONENT=NIFI2_MASTER
export NIFI_DEFAULT_HTTP_PORT=9190
export NIFI_DEFAULT_HTTPS_PORT=9191
export NIFI_ENV_FILE="${NIFI2_ENV_FILE:-${NIFI_ENV_FILE:-${SCRIPT_DIR}/configs/nifi2.env}}"

exec "${SCRIPT_DIR}/22_nifi-sample-smoke.sh" "$@"
