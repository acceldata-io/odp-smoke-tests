"""Offline unit tests for the service-check and sample-job layers (no cluster)."""
from framework.report import Collector
from framework.sample_jobs import SAMPLE_JOBS, SampleJob, resolve_script, skip_reason
from framework.service_checks import ServiceChecks, command_for


def test_every_sample_job_script_exists_in_repo():
    assert [j.script for j in SAMPLE_JOBS if resolve_script(j.script) is None] == []


def test_sample_job_skip_rules():
    installed = ["HDFS", "HIVE", "NIFI2", "JUPYTER"]
    by = {j.script: j for j in SAMPLE_JOBS}
    assert skip_reason(by["hdfs-headless-smoke.sh"], installed, []) is None
    assert "SPARK2" in skip_reason(by["hive-spark2-compat-smoke.sh"], installed, [])     # needs HIVE + SPARK2
    assert "not NIFI2" in skip_reason(by["nifi-sample-smoke.sh"], installed, [])          # explains the gap
    assert skip_reason(by["jupyterhub-sample-smoke.sh"], installed, []) is None           # any-of JUPYTER/JUPYTERHUB
    assert "not selected" in skip_reason(by["hdfs-headless-smoke.sh"], installed, ["HIVE"])
    assert skip_reason(by["ambari-quicklinks-ui-smoke.sh"], installed, []) is None
    assert "not tied" in skip_reason(by["ambari-quicklinks-ui-smoke.sh"], installed, ["HIVE"])


class FakeAmbari:
    cluster = "c1"

    def __init__(self):
        self.posts = []

    def get(self, path):
        if path.startswith("/stacks/"):
            return {"items": [{"StackServices": {"service_name": n, "service_check_supported": n != "KERBEROS_X"}}
                              for n in ("HDFS", "TEZ", "DRUID", "ZOOKEEPER", "KERBEROS_X")]}
        if "/requests/7?" in path:
            return {"Requests": {"request_status": "COMPLETED"}}
        raise AssertionError(path)

    def post(self, path, body):
        self.posts.append(body)
        return {"Requests": {"id": 7}}


DISC = {
    "cluster": {"version": "ODP-3.3"},
    "services": [{"service_name": "HDFS", "state": "STARTED"}, {"service_name": "TEZ", "state": "INSTALLED"},
                 {"service_name": "DRUID", "state": "INSTALLED"}, {"service_name": "ZOOKEEPER", "state": "STARTED",
                                                                    "maintenance_state": "ON"},
                 {"service_name": "MLFLOW", "state": "STARTED"}],
    "components": [{"component_name": "NAMENODE", "service_name": "HDFS", "category": "MASTER"},
                   {"component_name": "TEZ_CLIENT", "service_name": "TEZ", "category": "CLIENT"},
                   {"component_name": "DRUID_BROKER", "service_name": "DRUID", "category": "MASTER"}],
}


def test_service_check_eligibility_and_submit():
    amb = FakeAmbari()
    sc = ServiceChecks(amb, DISC, "run1")
    assert sc.skip_reason("HDFS") is None
    assert sc.skip_reason("TEZ") is None                       # client-only service: INSTALLED is its normal state
    assert "not STARTED" in sc.skip_reason("DRUID")
    assert "maintenance" in sc.skip_reason("ZOOKEEPER")
    assert "no service check" in sc.skip_reason("MLFLOW")      # not in stack's supported list
    sc.submit("HDFS")
    assert amb.posts[0]["RequestInfo"]["command"] == "HDFS_SERVICE_CHECK"
    assert amb.posts[0]["Requests/resource_filters"] == [{"service_name": "HDFS"}]
    assert sc.wait("HDFS", timeout=30, poll=0)["status"] == "COMPLETED"
    assert command_for("ZOOKEEPER") == "ZOOKEEPER_QUORUM_SERVICE_CHECK"


def test_summary_has_sample_job_section():
    c = Collector()
    c.add("t::j", "test_sample_job", {"job": "hdfs-headless-smoke"}, "passed", "")
    c.add("t::k", "test_sample_job", {"job": "nifi-sample-smoke"}, "skipped", "NIFI not installed (written for NIFI)")
    t = c.text("T")
    assert "SAMPLE JOBS" in t and "PASS  hdfs-headless-smoke" in t and "NIFI not installed" in t
