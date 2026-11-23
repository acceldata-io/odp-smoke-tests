"""Layer: sample jobs — runs this repo's existing per-service smoke scripts (*-smoke.sh) as test cases.

Same scripts and order as run-all-smoke.sh. A script runs only if its Ambari service is installed.
Scripts read configs/*.env, but exported variables win, so the pipeline passes the Ambari/Ranger
credentials and URL from the job parameters (the committed configs/ambari.env points at another cluster).
"""
import os
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent


@dataclass(frozen=True)
class SampleJob:
    script: str                 # canonical name; files may carry an ordering prefix (e.g. 1_hdfs-headless-smoke.sh)
    services: Tuple[str, ...]   # Ambari services the script exercises
    mode: str = "all"           # "all": every service must be installed; "any": at least one
    note: str = ""

    @property
    def name(self) -> str:
        return self.script[:-3] if self.script.endswith(".sh") else self.script

    @property
    def row(self) -> str:
        return self.services[0] if self.services else "AMBARI"


# Order follows run-all-smoke.sh. ambari-service-checks-smoke.sh is not listed: the service-check layer does that.
SAMPLE_JOBS: List[SampleJob] = [
    SampleJob("hdfs-headless-smoke.sh", ("HDFS",)),
    SampleJob("yarn-sample-smoke.sh", ("YARN",)),
    SampleJob("hive-sample-smoke.sh", ("HIVE",)),
    SampleJob("hive-spark2-compat-smoke.sh", ("HIVE", "SPARK2")),
    SampleJob("hbase-sample-smoke.sh", ("HBASE",)),
    SampleJob("oozie-sample-smoke.sh", ("OOZIE",)),
    SampleJob("zookeeper-sample-smoke.sh", ("ZOOKEEPER",)),
    SampleJob("kafka-sample-smoke.sh", ("KAFKA",)),
    SampleJob("kafka3-sample-smoke.sh", ("KAFKA3",)),
    SampleJob("schema-registry-sample-smoke.sh", ("REGISTRY",)),
    SampleJob("spark-sample-smoke.sh", ("SPARK3",), note="spark-shell from PATH"),
    SampleJob("spark2-pi-sample-smoke.sh", ("SPARK2",)),
    SampleJob("spark-3.3.3-pi-sample-smoke.sh", ("SPARK3_3_3_3",)),
    SampleJob("spark-3.5.1-pi-sample-smoke.sh", ("SPARK3_3_5_1",)),
    SampleJob("spark-3.5.5-pi-sample-smoke.sh", ("SPARK3",)),
    SampleJob("flink-sample-smoke.sh", ("FLINK",)),
    SampleJob("kudu-sample-smoke.sh", ("KUDU",)),
    SampleJob("impala-sample-smoke.sh", ("IMPALA",)),
    SampleJob("sqoop-smoke-test.sh", ("SQOOP",)),
    SampleJob("clickhouse-sample-smoke.sh", ("CLICKHOUSE",)),
    SampleJob("druid-sample-smoke.sh", ("DRUID",)),
    SampleJob("pinot-sample-smoke.sh", ("PINOT",)),
    SampleJob("ozone-sample-smoke.sh", ("OZONE",)),
    SampleJob("ambari-quicklinks-ui-smoke.sh", (), note="Ambari quick links"),
    SampleJob("zeppelin-editors-smoke.sh", ("ZEPPELIN",)),
    SampleJob("airflow-sample-smoke.sh", ("AIRFLOW",), note="written for AIRFLOW (not AIRFLOW3)"),
    SampleJob("nifi-sample-smoke.sh", ("NIFI",), note="written for NIFI (not NIFI2)"),
    SampleJob("nifi-registry-sample-smoke.sh", ("NIFI_REGISTRY",), note="written for NIFI_REGISTRY (not NIFI_REGISTRY2)"),
    SampleJob("jupyterhub-sample-smoke.sh", ("JUPYTER", "JUPYTERHUB"), mode="any"),
    SampleJob("httpfs-sample-smoke.sh", ("HTTPFS",)),
    SampleJob("trino-sample-smoke.sh", ("TRINO",)),
    SampleJob("hue-sample-smoke.sh", ("HUE",)),
    SampleJob("knox-sample-smoke.sh", ("KNOX",)),
    SampleJob("infra-solr-sample-smoke.sh", ("AMBARI_INFRA_SOLR",)),
    SampleJob("ranger-plugin-connection-smoke.sh", ("RANGER",)),
    SampleJob("ranger-kms-sample-smoke.sh", ("RANGER_KMS",)),
]


def resolve_script(script: str, root: Path = REPO_ROOT) -> Optional[Path]:
    """Exact name, else the lowest-sorted '<prefix>_<name>' (same rule as run-all-smoke.sh)."""
    exact = root / script
    if exact.is_file():
        return exact
    matches = sorted(root.glob(f"*_{script}"))
    return matches[0] if matches else None


def skip_reason(job: SampleJob, installed: Iterable[str], selected: Iterable[str]) -> Optional[str]:
    installed, selected = set(installed), set(selected)
    if job.services:
        present = [s for s in job.services if s in installed]
        ok = bool(present) if job.mode == "any" else len(present) == len(job.services)
        if not ok:
            need = " or ".join(job.services) if job.mode == "any" else " + ".join(job.services)
            return f"{need} not installed" + (f" ({job.note})" if job.note else "")
        if selected and not (set(job.services) & selected):
            return "service not selected (SERVICES filter)"
    elif selected:
        return "not tied to a selected service (SERVICES filter)"
    if resolve_script(job.script) is None:
        return f"script {job.script} not found in repo"
    return None


def run(job: SampleJob, env_extra: dict, timeout: int, log_path: Path) -> Tuple[int, str, float]:
    """Run the script with bash from the repo root; kill the whole process group on timeout.
    Returns (exit code, combined output, seconds). Exit code 124 = timed out (like timeout(1))."""
    script = resolve_script(job.script)
    env = dict(os.environ)
    env.update({k: v for k, v in env_extra.items() if v})
    start = time.time()
    proc = subprocess.Popen(["bash", str(script)], cwd=str(REPO_ROOT), env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                            start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=timeout)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, _ = proc.communicate()
        out = (out or "") + f"\nERROR: {job.script} timed out after {timeout}s (process group killed)\n"
        rc = 124
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.write_text(out or "")
    return rc, out or "", time.time() - start
