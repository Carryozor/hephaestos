"""Creation automatique des monitors Kuma : un seul par jeu actif, jamais deux fois."""
import asyncio

import pytest

from app import kuma
from app.config import KumaSettings
from tests.test_sanity import make_app

CFG = KumaSettings(url="http://kuma:3001", probe_base_url="http://heph:8710",
                   parent_id=246, notification_ids=(1, 3))


class FakeKuma:
    def __init__(self, urls=(), error=None):
        self.urls, self.error, self.added, self.sessions = list(urls), error, [], 0

    async def __call__(self, url, token, wanted):
        assert (url, token) == (CFG.url, "jeton")
        self.sessions += 1
        if self.error:
            raise self.error
        self.added += [m for m in wanted if m["url"] not in self.urls]


@pytest.fixture
def app(tmp_path):
    app = make_app(tmp_path)
    kuma.setup(app, CFG, tmp_path)
    (tmp_path / kuma.TOKEN_FILE).write_text("jeton\n")
    return app


def _sync(app, fake, times=1):
    app.state.kuma.create_missing = fake

    async def run():
        for _ in range(times):
            kuma.schedule_sync(app)
            while app.state.kuma.task is not None and not app.state.kuma.task.done():
                await asyncio.sleep(0)
            kuma_task = app.state.kuma.task
            if kuma_task is None:
                await asyncio.sleep(0)
    asyncio.run(run())


def test_creates_one_monitor_per_active_game(app):
    fake = FakeKuma()
    _sync(app, fake)
    (monitor,) = fake.added
    assert monitor["name"] == "Palworld"
    assert monitor["url"] == "http://heph:8710/api/public/status/palworld"
    assert (monitor["type"], monitor["jsonPath"], monitor["jsonPathOperator"],
            monitor["expectedValue"]) == ("json-query", "message", "contains", "OK")
    assert monitor["parent"] == 246
    assert monitor["notificationIDList"] == {"1": True, "3": True}


def test_existing_monitor_not_duplicated(app):
    fake = FakeKuma(urls=["http://heph:8710/api/public/status/palworld"])
    _sync(app, fake)
    assert fake.added == [] and fake.sessions == 1


def test_known_game_never_recreated(app, tmp_path):
    """Ligne supprimee a la main dans Kuma : on ne la recree pas, meme apres redemarrage."""
    fake = FakeKuma()
    _sync(app, fake, times=3)
    assert fake.sessions == 1
    kuma.setup(app, CFG, tmp_path)
    _sync(app, fake)
    assert fake.sessions == 1


def test_inactive_game_ignored(app):
    data = app.state.store._load()
    data["servers_registry"]["palworld"]["status"] = "installing"
    app.state.store._dump(data)
    fake = FakeKuma()
    _sync(app, fake)
    assert fake.sessions == 0


def test_failure_is_swallowed_then_retried_after_cooldown(app):
    now = [1000.0]
    app.state.kuma.clock = lambda: now[0]
    fake = FakeKuma(error=kuma.KumaError("refus"))
    _sync(app, fake, times=2)
    assert fake.sessions == 1
    now[0] += kuma.RETRY_SECONDS + 1
    fake.error = None
    _sync(app, fake)
    assert fake.sessions == 2 and len(fake.added) == 1


def test_no_token_or_no_config_does_nothing(app, tmp_path):
    fake = FakeKuma()
    (tmp_path / kuma.TOKEN_FILE).unlink()
    _sync(app, fake)
    kuma.setup(app, None, tmp_path)
    kuma.schedule_sync(app)
    assert fake.sessions == 0


def test_token_never_logged(app, caplog):
    _sync(app, FakeKuma(error=RuntimeError("boom jeton")))
    assert "jeton" not in caplog.text and "kuma" in caplog.text.lower()


def test_agent_poll_triggers_sync(app, monkeypatch):
    from fastapi.testclient import TestClient
    calls = []
    monkeypatch.setattr(kuma, "schedule_sync", calls.append)
    r = TestClient(app).get("/api/agent/orders", headers={"Authorization": "Bearer agent-t"})
    assert r.status_code == 200 and calls == [app]


def test_settings_from_env():
    assert kuma.settings_from_env({}) is None
    env = {"HEPHAESTOS_KUMA_URL": "http://k:3001/", "HEPHAESTOS_PROBE_BASE_URL": "http://h:8710/",
           "HEPHAESTOS_KUMA_PARENT": "246", "HEPHAESTOS_KUMA_NOTIFICATIONS": "1, 3"}
    assert kuma.settings_from_env(env) == KumaSettings("http://k:3001", "http://h:8710", 246, (1, 3))
    with pytest.raises(ValueError):
        kuma.settings_from_env({"HEPHAESTOS_KUMA_URL": "http://k:3001"})
    with pytest.raises(ValueError):
        kuma.settings_from_env({**env, "HEPHAESTOS_KUMA_PARENT": "abc"})


class FakeSocket:
    """Rejoue le protocole Kuma 2.5 : un appel emis avant "loginRequired" est perdu."""
    events = [("info", {}), ("loginRequired",), ("monitorList", {"1": {"url": "http://deja"}})]

    def __init__(self):
        self.queue, self.ready, self.calls = list(self.events), False, []

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return None

    async def connect(self, url, **_):
        self.url = url

    async def receive(self):
        event = self.queue.pop(0)
        self.ready = self.ready or event[0] == "loginRequired"
        return list(event)

    async def call(self, event, data=None, timeout=None):
        assert self.ready, f"{event} emis trop tot"
        self.calls.append((event, data))
        if event == "loginByToken" and data != "bon":
            return {"ok": False, "msg": "authInvalidToken"}
        if event == "login" and not data["token"]:
            return {"tokenRequired": True}
        return {"ok": True, "token": "nouveau"}


@pytest.fixture
def sock(monkeypatch):
    fake = FakeSocket()
    monkeypatch.setattr(kuma.socketio, "AsyncSimpleClient", lambda: fake)
    return fake


def test_socket_waits_for_kuma_then_adds_only_missing(sock):
    wanted = [{"name": "A", "url": "http://deja"}, {"name": "B", "url": "http://neuf"}]
    asyncio.run(kuma.create_missing_monitors("http://k", "bon", wanted))
    assert [c[0] for c in sock.calls] == ["loginByToken", "getMonitorList", "add"]
    assert sock.calls[-1][1]["name"] == "B"


def test_socket_invalid_token_raises(sock):
    with pytest.raises(kuma.KumaError, match="authInvalidToken"):
        asyncio.run(kuma.create_missing_monitors("http://k", "faux", []))


def test_login_returns_token_or_asks_for_2fa(sock):
    assert asyncio.run(kuma.login("http://k", "u", "p", "123456")) == "nouveau"
    sock.queue = list(FakeSocket.events)
    with pytest.raises(kuma.KumaError, match="2FA"):
        asyncio.run(kuma.login("http://k", "u", "p", ""))
