"""Layer: sample jobs — the repo's per-service smoke scripts (hdfs, hive, kafka, spark, …) run as test cases."""
import pytest

from framework import attach
from framework.sample_jobs import SAMPLE_JOBS, run, skip_reason

pytestmark = [pytest.mark.tier_basic, pytest.mark.dim_fn]


@pytest.mark.timeout(4000)
@pytest.mark.parametrize("job", SAMPLE_JOBS, ids=[j.name for j in SAMPLE_JOBS])
def test_sample_job(settings, discovery, selected, job):
    if not settings.run_sample_jobs:
        pytest.skip("sample jobs disabled (RUN_SAMPLE_JOBS=false)")
    installed = [s["service_name"] for s in discovery["services"]]
    reason = skip_reason(job, installed, settings.services and selected)
    if reason:
        pytest.skip(reason)
    env = {
        "AMBARI_BASE_URL": discovery["ambari_url"], "AMBARI_USER": settings.ambari_user,
        "AMBARI_PASSWORD": settings.ambari_password, "CLUSTER_NAME": discovery["cluster"]["name"],
        "RANGER_USER": settings.ranger_user, "RANGER_PASSWORD": settings.ranger_password,
        # never let a sample job install, reconfigure or restart anything on a shared cluster
        "TRINO_RUN_SETUP": "0", "HUE_RUN_SETUP": "0", "HTTPFS_RUN_SETUP": "0", "SQOOP_MYSQL_SETUP": "0",
        "LOG_VERIFY_RESTART": "0",
    }
    log = settings.report_dir / "sample-jobs" / f"{job.name}.log"
    rc, output, seconds = run(job, env, settings.sample_job_timeout, log)
    attach.file(f"{job.script} output", log)
    if rc != 0:
        tail = "\n".join(output.strip().splitlines()[-25:])
        pytest.fail(f"{job.script} exited {rc} after {seconds:.0f}s (full log: reports/sample-jobs/{job.name}.log)\n"
                    f"{tail}", pytrace=False)
