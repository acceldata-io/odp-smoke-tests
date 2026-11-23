"""Layer 0 health (STD-HL): hosts heartbeating, components started, no CRITICAL alerts — per service."""
import pytest

from framework import attach, component_logs

MAX_LOG_FETCHES = 5  # per test, to keep runs fast when many components are down

pytestmark = [pytest.mark.tier_basic, pytest.mark.dim_hl]


def test_hosts_heartbeating(discovery):
    bad = [f'{h["host_name"]}: {h.get("host_state")}' for h in discovery["hosts"] if h.get("host_state") != "HEALTHY"]
    if bad:
        pytest.fail("hosts not HEALTHY in Ambari: " + "; ".join(bad), pytrace=False)


def test_components_started(settings, discovery, service):
    category = {c["component_name"]: c.get("category") for c in discovery["components"]}
    rows = [hc for hc in discovery["host_components"]
            if hc.get("service_name") == service and category.get(hc["component_name"]) != "CLIENT"]
    if not rows:
        pytest.skip(f"{service} has only client components")
    down = [r for r in rows if r["state"] != "STARTED" and r.get("maintenance_state") != "ON"]
    if down:
        what = ", ".join(f'{r["component_name"]}@{r["host_name"]}={r["state"]}' for r in down)
        why = _component_logs(settings, discovery, service, [(r["component_name"], r["host_name"]) for r in down])
        pytest.fail(f"{service} components not STARTED: {what}{why}", pytrace=False)


def test_no_critical_alerts(settings, discovery, service):
    alerts = [a for a in discovery["alerts"]["CRITICAL"]
              if a.get("service_name") == service and a.get("maintenance_state") != "ON"]
    msgs = [f'{a["definition_name"]}@{a.get("host_name") or "-"}: {_first_line(a.get("text"))}' for a in alerts]
    if msgs:
        for a in alerts:  # full alert text (often contains the probe's traceback)
            attach.text(f'alert {a["definition_name"]}@{a.get("host_name") or "-"}', a.get("text") or "")
        hosted = [(a["component_name"], a["host_name"]) for a in alerts if a.get("host_name") and a.get("component_name")]
        why = _component_logs(settings, discovery, service, list(dict.fromkeys(hosted)))
        pytest.fail(f"{service} CRITICAL alerts:\n  " + "\n  ".join(msgs) + why, pytrace=False)


def _component_logs(settings, discovery, service, items):
    """Attach each failing component's log tail (from its host) and return its recent error lines for the message."""
    hints = []
    for component, host in items[:MAX_LOG_FETCHES]:
        ip = component_logs.ip_of(settings, discovery, host)
        if not ip:
            hints.append(f"{component}@{host}: host not in the IP list, cannot read its logs")
            continue
        text, errors = component_logs.fetch(settings, ip, service, component)
        attach.text(f"{component}@{host} - log tail", text)
        hints.append(f"{component}@{host} recent log errors:\n    " + ("\n    ".join(errors) if errors else
                     "(none found - see the attached log tail)"))
    return ("\n" + "\n".join(hints)) if hints else ""


def _first_line(text, limit=200):
    """Alert texts often embed a Python traceback; the first line carries the actual reason."""
    line = (text or "").strip().splitlines()[0] if (text or "").strip() else ""
    return line.split(" (Traceback")[0][:limit]
