"""Layer: Ambari service checks (STD-SC-01) — the same "Run Service Check" as in the Ambari UI.

All eligible checks are submitted up front (Ambari queues them); each test then waits for its own request.
Logic mirrors the repo's ambari-service-checks-smoke.sh (ZooKeeper override, stack `service_check_supported`).
"""
import time
from typing import Dict, Optional

from framework.ambari import Ambari, AmbariError

TERMINAL = {"COMPLETED", "FAILED", "ABORTED", "TIMEDOUT", "SKIPPED_FAILED"}
COMMAND_OVERRIDES = {"ZOOKEEPER": "ZOOKEEPER_QUORUM_SERVICE_CHECK"}  # same special case as the Ambari UI


def command_for(service: str) -> str:
    return COMMAND_OVERRIDES.get(service, f"{service}_SERVICE_CHECK")


class ServiceChecks:
    def __init__(self, ambari: Ambari, discovery: dict, run_id: str):
        self.ambari = ambari
        self.discovery = discovery
        self.run_id = run_id
        self.requests: Dict[str, dict] = {}   # service -> {"id", "submitted"} or {"error"}
        self.supported = self._supported_services()

    def _supported_services(self) -> Optional[set]:
        version = self.discovery["cluster"].get("version") or ""
        if "-" not in version:
            return None
        stack, ver = version.split("-", 1)
        try:
            data = self.ambari.get(f"/stacks/{stack}/versions/{ver}/services?fields=StackServices/service_name,"
                                   f"StackServices/service_check_supported")
        except AmbariError:
            return None  # unknown -> try every service
        return {i["StackServices"]["service_name"] for i in data.get("items", [])
                if i["StackServices"].get("service_check_supported")}

    def skip_reason(self, service: str) -> Optional[str]:
        info = next((s for s in self.discovery["services"] if s["service_name"] == service), None)
        if info is None:
            return "service not installed"
        if self.supported is not None and service not in self.supported:
            return "stack defines no service check for this service"
        if info.get("maintenance_state") == "ON":
            return "service is in maintenance mode"
        categories = {c.get("category") for c in self.discovery["components"] if c.get("service_name") == service}
        client_only = categories <= {"CLIENT"}
        if info.get("state") != "STARTED" and not client_only:
            return f"service state is {info.get('state')} (not STARTED) - see the health checks"
        return None

    def submit(self, service: str) -> None:
        body = {
            "RequestInfo": {"context": f"{service} Service Check (odp-smoke-tests {self.run_id})",
                            "command": command_for(service)},
            "Requests/resource_filters": [{"service_name": service}],
        }
        try:
            resp = self.ambari.post(f"/clusters/{self.ambari.cluster}/requests", body)
            self.requests[service] = {"id": resp["Requests"]["id"], "submitted": time.time()}
        except (AmbariError, KeyError) as e:
            self.requests[service] = {"error": f"could not submit {command_for(service)}: {e}"}

    def wait(self, service: str, timeout: int, poll: int = 10) -> dict:
        req = self.requests.get(service, {})
        if "error" in req:
            return {"status": "SUBMIT_FAILED", "detail": req["error"]}
        deadline = req["submitted"] + timeout
        path = f"/clusters/{self.ambari.cluster}/requests/{req['id']}?fields=Requests/request_status,Requests/progress_percent"
        status = "UNKNOWN"
        while time.time() < deadline:
            try:
                status = self.ambari.get(path)["Requests"].get("request_status", "UNKNOWN")
            except AmbariError:
                status = "UNKNOWN"
            if status in TERMINAL:
                break
            time.sleep(poll)
        else:
            status = f"STILL_{status}_AFTER_{timeout}s"
        return {"status": status, "request_id": req["id"],
                "detail": "" if status == "COMPLETED" else self.task_output(req["id"])}

    def task_output(self, request_id: int, tail: int = 40) -> str:
        """stderr (or stdout) tail of every task that did not complete — the same text the Ambari UI shows."""
        try:
            data = self.ambari.get(f"/clusters/{self.ambari.cluster}/requests/{request_id}/tasks?fields=Tasks/status,"
                                   f"Tasks/host_name,Tasks/role,Tasks/stderr,Tasks/stdout")
        except AmbariError as e:
            return f"(could not read task output: {e})"
        parts = []
        for item in data.get("items", []):
            t = item["Tasks"]
            if t.get("status") == "COMPLETED":
                continue
            text = (t.get("stderr") or "").strip() or (t.get("stdout") or "").strip()
            lines = text.splitlines()[-tail:]
            parts.append(f"--- {t.get('role')} on {t.get('host_name')}: {t.get('status')}\n" + "\n".join(lines))
        return "\n".join(parts) or "(no task output)"
