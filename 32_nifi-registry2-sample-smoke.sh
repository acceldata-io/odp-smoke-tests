#!/usr/bin/env bash
#
# Quick smoke for Apache NiFi Registry 2 (Ambari service NIFI_REGISTRY2).
# Wraps 23_nifi-registry-sample-smoke.sh with NiFi Registry 2 discovery defaults.
#
# Usage:
#   ./nifi-registry2-sample-smoke.sh
#   NIFI_REGISTRY_SKIP_WRITE=1 ./nifi-registry2-sample-smoke.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export NIFI_REGISTRY_AMBARI_SERVICE=NIFI_REGISTRY2
export NIFI_REGISTRY_MASTER_COMPONENT=NIFI_REGISTRY2_MASTER
export NIFI_REGISTRY_DEFAULT_HTTP_PORT=62080
export NIFI_REGISTRY_DEFAULT_HTTPS_PORT=62443
export NIFI_REGISTRY_ENV_FILE="${NIFI_REGISTRY2_ENV_FILE:-${NIFI_REGISTRY_ENV_FILE:-${SCRIPT_DIR}/configs/nifi-registry2.env}}"

exec "${SCRIPT_DIR}/23_nifi-registry-sample-smoke.sh" "$@"
