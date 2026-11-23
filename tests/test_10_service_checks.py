"""Layer: Ambari service checks for every installed service (same as "Run Service Check" in the Ambari UI)."""
import pytest

from framework import attach
from framework.service_checks import ServiceChecks, command_for

pytestmark = [pytest.mark.tier_basic, pytest.mark.dim_sc]


@pytest.fixture(scope="session")
def service_checks(settings, discovery, selected):
    if not settings.run_service_checks:
        pytest.skip("service checks disabled (RUN_SERVICE_CHECKS=false)")
    sc = ServiceChecks(discovery["_ambari"], discovery, settings.run_id)
    for svc in selected:  # submit everything up front; Ambari queues the requests
        if sc.skip_reason(svc) is None:
            sc.submit(svc)
    return sc


@pytest.mark.timeout(4000)
def test_service_check(settings, service_checks, service):
    reason = service_checks.skip_reason(service)
    if reason:
        pytest.skip(reason)
    result = service_checks.wait(service, settings.service_check_timeout)
    attach.text(f"{command_for(service)} - Ambari task output", result["detail"])
    if result["status"] != "COMPLETED":
        pytest.fail(f"{command_for(service)} {result['status']} (Ambari request {result.get('request_id', '-')})\n"
                    f"{result['detail']}", pytrace=False)
