"""Sondes publiques lues par Uptime Kuma : /api/public/health et /api/public/update.
Regle commune : un jeu eteint VOLONTAIREMENT (ordre stop abouti) n'est pas une panne ;
un process tombe tout seul en est une."""
import json
from datetime import UTC, datetime, timedelta

import httpx
import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from tests.test_sanity import activate_all_servers, make_app, make_settings

PUBLIC_BUILD = "24088465"  # cf. STEAM_JSON (tests/test_sanity.py)
AGENT = {"Authorization": "Bearer agent-t"}
HEALTH = "/api/public/health/palworld"
UPDATE = "/api/public/update/palworld"


@pytest.fixture
def client(tmp_path):
    return TestClient(make_app(tmp_path))


def _report(client, process_up, buildid=PUBLIC_BUILD):
    r = client.post("/api/agent/state", headers=AGENT,
                    json={"servers": {"palworld": {"buildid": buildid, "process_up": process_up}}})
    assert r.status_code == 200


def _edit_state(tmp_path, mutate):
    path = tmp_path / "state.json"
    data = json.loads(path.read_text())
    mutate(data)
    path.write_text(json.dumps(data))


def _set_desired(tmp_path, value):
    _edit_state(tmp_path, lambda d: d.update(servers_desired_state={"palworld": value}))


def _age_state(tmp_path, minutes):
    old = (datetime.now(UTC) - timedelta(minutes=minutes)).isoformat()
    _edit_state(tmp_path, lambda d: d["servers"]["palworld"].update(last_seen=old))


# --- en ligne ---

def test_health_ok_when_stopped_voluntarily(client, tmp_path):
    _report(client, process_up=False)
    _set_desired(tmp_path, "stopped")
    r = client.get(HEALTH)
    assert r.status_code == 200
    assert r.json() == {"ok": True, "reason": "arret volontaire"}


def test_health_down_when_process_crashed(client, tmp_path):
    _report(client, process_up=False)
    _set_desired(tmp_path, "running")
    assert client.get(HEALTH).status_code == 503


def test_health_voluntary_stop_survives_silent_agent(client, tmp_path):
    _report(client, process_up=False)
    _set_desired(tmp_path, "stopped")
    _age_state(tmp_path, 60)
    assert client.get(HEALTH).status_code == 200


def test_health_stop_then_start_orders_toggle_the_rule(tmp_path):
    """Parcours reel : c'est l'ordre abouti, pas un etat pose a la main, qui compte."""
    from tests.test_sanity import make_logged_in_client
    client = make_logged_in_client(tmp_path)
    _report(client, process_up=False)
    assert client.get(HEALTH).status_code == 503
    for order_type, expected in (("stop", 200), ("start", 503)):
        order = client.post(f"/api/servers/palworld/{order_type}").json()
        for status in ("running", "done"):
            client.post(f"/api/agent/orders/{order['id']}", headers=AGENT, json={"status": status})
        assert client.get(HEALTH).status_code == expected


# --- mise a jour ---

def test_update_up_to_date(client):
    _report(client, process_up=True)
    r = client.get(UPDATE)
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    assert r.text == f"OK: a_jour (build {PUBLIC_BUILD})"


def test_update_available_has_no_ok_marker(client, tmp_path):
    _report(client, process_up=True, buildid="1")
    _set_desired(tmp_path, "running")
    r = client.get(UPDATE)
    assert r.text == f"MAJ_dispo build 1 -> {PUBLIC_BUILD}"
    assert "OK:" not in r.text


def test_update_available_is_silent_when_stopped_voluntarily(client, tmp_path):
    _report(client, process_up=False, buildid="1")
    _set_desired(tmp_path, "stopped")
    assert client.get(UPDATE).text == "OK: arret volontaire"


def test_update_available_still_reported_when_crashed(client, tmp_path):
    _report(client, process_up=False, buildid="1")
    _set_desired(tmp_path, "running")
    assert client.get(UPDATE).text.startswith("MAJ_dispo")


def test_update_available_reported_if_running_despite_stop(client, tmp_path):
    """Jeu relance a la main sous Windows : il tourne, donc il est de nouveau surveille."""
    _report(client, process_up=True, buildid="1")
    _set_desired(tmp_path, "stopped")
    assert client.get(UPDATE).text.startswith("MAJ_dispo")


def test_update_unknown_without_state(client):
    assert client.get(UPDATE).text == "INCONNU: build local non rapporte"


def test_update_unknown_when_steam_unreachable(tmp_path):
    http = httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(500)))
    client = TestClient(activate_all_servers(create_app(make_settings(tmp_path), http_client=http)))
    _report(client, process_up=True)
    assert client.get(UPDATE).text == "INCONNU: build public indisponible"


def test_update_unknown_server_404(client):
    assert client.get("/api/public/update/doom").status_code == 404
