"""Mise a jour de l'agent Windows depuis l'interface, et alerte quand il est en retard."""
import base64
import hashlib
import json
from pathlib import Path

import pytest

from app import agent_release, kuma
from tests.test_kuma import CFG, FakeKuma, _sync
from tests.test_sanity import make_app, make_logged_in_client

AGENT_DIR = Path(__file__).parent.parent / "agent"
AGENT = {"Authorization": "Bearer agent-t"}


def _release(tmp_path, version="2.6.0"):
    directory = tmp_path / "agent"
    directory.mkdir()
    (directory / "hephaestos-agent.ps1").write_bytes(b"# agent\n")
    files = {"hephaestos-agent.ps1": hashlib.sha256(b"# agent\n").hexdigest()}
    (directory / "release.json").write_text(json.dumps({"version": version, "files": files}))
    (directory / "release.sig").write_text("c2lnbmF0dXJl\n")
    return directory


@pytest.fixture
def client(tmp_path):
    c = make_logged_in_client(tmp_path)
    c.app.state.agent_release = agent_release.load(_release(tmp_path))
    return c


def _report(client, version):
    assert client.post("/api/agent/state", headers=AGENT,
                       json={"servers": {}, "agent_version": version}).status_code == 200


def _message(client):
    return client.get("/api/public/agent").json()["message"]


def test_release_served_to_agent_byte_for_byte(client, tmp_path):
    body = client.get("/api/agent/release", headers=AGENT).json()
    assert base64.b64decode(body["manifest_b64"]) == (tmp_path / "agent/release.json").read_bytes()
    assert base64.b64decode(body["files"]["hephaestos-agent.ps1"]) == b"# agent\n"
    assert body["signature_b64"] == "c2lnbmF0dXJl"


def test_release_requires_agent_token(client):
    assert client.get("/api/agent/release").status_code == 401


def test_release_404_without_bundle(tmp_path):
    c = make_logged_in_client(tmp_path)
    assert c.get("/api/agent/release", headers=AGENT).status_code == 404


def test_inconsistent_release_is_disabled(tmp_path):
    directory = _release(tmp_path)
    (directory / "hephaestos-agent.ps1").write_bytes(b"# modifie sans re-signer\n")
    assert agent_release.load(directory) is None


def test_bundled_release_is_up_to_date_with_sources():
    """Echoue si agent/ a ete modifie sans relancer deploy/sign-agent.sh."""
    release = agent_release.load(AGENT_DIR)
    assert release is not None
    assert f'HephAgentVersion = "{release.version}"' in (AGENT_DIR / "hephaestos-agent.ps1").read_text()


def test_update_creates_single_order(client):
    _report(client, "2.5.0")
    assert client.post("/api/agent-update").status_code == 201
    assert client.post("/api/agent-update").status_code == 409
    (order,) = client.get("/api/agent/orders", headers=AGENT).json()["orders"]
    assert (order["type"], order["server"], order["author"]) == ("update_agent", "_agent", "tester")
    listing = client.get("/api/servers").json()
    assert (listing["agent_update"], listing["agent_updating"]) == ("2.6.0", True)


@pytest.mark.parametrize("seen", ["2.6.0", "2.7.0", "2.4.0", "n/a"])
def test_update_refused(client, seen):
    """A jour, plus recent, trop ancien pour connaitre l'ordre, illisible."""
    _report(client, seen)
    assert client.post("/api/agent-update").status_code == 409
    assert client.get("/api/agent/orders", headers=AGENT).json()["orders"] == []


def test_update_forbidden_without_admin_role(client):
    _report(client, "2.5.0")
    data = client.app.state.store._load()
    data["users"]["tester"]["role"] = "user"
    client.app.state.store._dump(data)
    assert client.post("/api/agent-update").status_code == 403


def test_update_requires_login(client):
    client.cookies.clear()
    assert client.post("/api/agent-update").status_code == 401


def test_probe_messages(client):
    assert _message(client).startswith("ERREUR - aucun agent")
    _report(client, "2.5.0")
    assert _message(client) == "ERREUR - agent 2.5.0, version 2.6.0 à installer"
    _report(client, "2.6.0")
    assert _message(client) == "OK - agent 2.6.0 à jour"
    client.app.state.agent_release = None
    assert _message(client).startswith("OK - agent 2.6.0")


def test_version_order_is_numeric(tmp_path):
    release = agent_release.load(_release(tmp_path, version="2.10.0"))
    assert agent_release.is_outdated(release, "2.9.0")
    assert not agent_release.is_outdated(release, None)


def test_kuma_monitor_created_once_for_agent(tmp_path):
    app = make_app(tmp_path)
    app.state.agent_release = agent_release.load(_release(tmp_path))
    kuma.setup(app, CFG, tmp_path)
    (tmp_path / kuma.TOKEN_FILE).write_text("jeton\n")
    (tmp_path / kuma.KNOWN_FILE).write_text('["palworld"]')
    fake = FakeKuma()
    _sync(app, fake, times=2)
    (monitor,) = fake.added
    assert monitor["url"] == "http://heph:8710/api/public/agent"
    assert fake.sessions == 1
    assert set(json.loads((tmp_path / kuma.KNOWN_FILE).read_text())) == {"palworld", kuma.AGENT_KEY}


def test_docker_image_files_match_manifest():
    """Tout fichier du manifeste est copie par le Dockerfile (glob *.ps1 + noms explicites)."""
    dockerfile = (AGENT_DIR.parent / "deploy/Dockerfile").read_text()
    for name in json.loads((AGENT_DIR / "release.json").read_text())["files"]:
        assert name.endswith(".ps1") or f"agent/{name}" in dockerfile
