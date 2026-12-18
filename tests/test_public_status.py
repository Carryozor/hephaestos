"""Sondes publiques lues par Uptime Kuma : /api/public/health et /api/public/status.
Regle commune : un jeu eteint VOLONTAIREMENT (ordre stop abouti) n'est pas une panne ;
un process tombe tout seul en est une."""
import json
from datetime import UTC, datetime, timedelta

import httpx
import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from app.storage import ORDER_CANCELLED_DETAIL
from tests.test_sanity import activate_all_servers, make_app, make_settings

PUBLIC_BUILD = "24088465"  # cf. STEAM_JSON (tests/test_sanity.py)
AGENT = {"Authorization": "Bearer agent-t"}
HEALTH = "/api/public/health/palworld"
STATUS = "/api/public/status/palworld"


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


# --- etat unique affiche par Kuma ---

def _message(client):
    r = client.get(STATUS)
    assert r.status_code == 200
    return r.json()["message"]


def _add_order(tmp_path, status, kind="update", minutes_ago=5, detail=None):
    created = (datetime.now(UTC) - timedelta(minutes=minutes_ago)).isoformat()
    order = {"id": f"{kind}-{status}-{minutes_ago}", "server": "palworld", "type": kind,
             "status": status, "created": created, "detail": detail}
    _edit_state(tmp_path, lambda d: d["orders"].append(order))


def test_status_says_stopped_voluntarily(client, tmp_path):
    _report(client, process_up=False, buildid="1")
    _set_desired(tmp_path, "stopped")
    assert _message(client) == "OK - serveur éteint volontairement"


def test_status_online_up_to_date(client):
    _report(client, process_up=True)
    assert _message(client) == f"OK - en ligne, à jour (build {PUBLIC_BUILD})"


def test_status_pending_update_is_not_an_error(client):
    _report(client, process_up=True, buildid="1")
    assert _message(client) == f"OK - en ligne, mise à jour en attente (1 -> {PUBLIC_BUILD})"


def test_status_crashed(client, tmp_path):
    _report(client, process_up=False)
    _set_desired(tmp_path, "running")
    assert _message(client) == "ERREUR - serveur tombé"


def test_status_failed_update_is_an_error(client, tmp_path):
    _report(client, process_up=True, buildid="1")
    _add_order(tmp_path, "failed")
    assert _message(client) == f"ERREUR - mise à jour échouée (1 -> {PUBLIC_BUILD})"


def test_status_failed_update_forgotten_once_up_to_date(client, tmp_path):
    _report(client, process_up=True)
    _add_order(tmp_path, "failed")
    assert _message(client).startswith("OK - ")


def test_status_last_update_order_wins(client, tmp_path):
    _report(client, process_up=True, buildid="1")
    _add_order(tmp_path, "failed", minutes_ago=90)
    _add_order(tmp_path, "done", minutes_ago=10)
    assert _message(client).startswith("OK - ")


def test_status_cancelled_update_is_not_a_failure(client, tmp_path):
    _report(client, process_up=True, buildid="1")
    _add_order(tmp_path, "failed", detail=ORDER_CANCELLED_DETAIL)
    assert _message(client).startswith("OK - ")


@pytest.mark.parametrize("kind", ["update", "restart"])
def test_status_process_down_during_running_order(client, tmp_path, kind):
    _report(client, process_up=False)
    _add_order(tmp_path, "running", kind=kind)
    assert _message(client) == "OK - redémarrage ou mise à jour en cours"


def test_status_stuck_order_does_not_hide_a_crash(client, tmp_path):
    _report(client, process_up=False)
    _add_order(tmp_path, "running", minutes_ago=61)
    assert _message(client) == "ERREUR - serveur tombé"


def test_status_silent_agent(client, tmp_path):
    _report(client, process_up=True)
    _age_state(tmp_path, 11)
    assert _message(client) == "ERREUR - agent Windows muet"


def test_status_without_report(client):
    assert _message(client) == "ERREUR - aucun état rapporté par l'agent"


def test_status_when_steam_unreachable(tmp_path):
    http = httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(500)))
    client = TestClient(activate_all_servers(create_app(make_settings(tmp_path), http_client=http)))
    _report(client, process_up=True)
    assert _message(client) == f"OK - en ligne (build {PUBLIC_BUILD})"


def test_status_unknown_server_404(client):
    assert client.get("/api/public/status/doom").status_code == 404
