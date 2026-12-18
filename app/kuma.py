"""Liaison optionnelle avec Uptime Kuma : chaque jeu actif obtient son monitor, une fois.

Kuma n'a pas d'API REST de creation : on passe par le socket.io de son interface, avec un
jeton de session obtenu par deploy/kuma-login.py. Ce jeton donne TOUS les droits sur Kuma :
fichier 0600 a part, jamais dans state.json ni dans les logs.

Un jeu deja traite est memorise : une ligne supprimee a la main dans Kuma n'est pas recreee,
et Kuma n'est contacte que lorsqu'un nouveau jeu apparait. Rien n'est jamais modifie ni
supprime cote Kuma.
"""
import asyncio
import json
import logging
import time
from collections.abc import Awaitable, Callable, Mapping
from pathlib import Path

import socketio
from fastapi import FastAPI

from app.config import KumaSettings

logger = logging.getLogger(__name__)

TOKEN_FILE = "kuma-token"
KNOWN_FILE = "kuma-monitors.json"
RETRY_SECONDS = 600
TIMEOUT_SECONDS = 15
CHECK_INTERVAL_SECONDS = 60
CHECK_RETRIES = 5
# Cle memorisee pour le monitor de version de l'agent ("@" : impossible pour un jeu)
AGENT_KEY = "@agent"

CreateMissing = Callable[[str, str, list[dict]], Awaitable[None]]


class KumaError(Exception):
    """Refus ou reponse inattendue de Kuma (message sans secret)."""


class KumaLink:
    def __init__(self, cfg: KumaSettings, data_dir: Path):
        self.cfg = cfg
        self.token_path = data_dir / TOKEN_FILE
        self.known_path = data_dir / KNOWN_FILE
        self.clock: Callable[[], float] = time.monotonic  # injectable pour les tests
        self.create_missing: CreateMissing = create_missing_monitors
        self.task: asyncio.Task | None = None
        self.failed_at: float | None = None

    def known(self) -> set[str]:
        if not self.known_path.exists():
            return set()
        return set(json.loads(self.known_path.read_text()))

    def remember(self, names: set[str]) -> None:
        tmp = self.known_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(sorted(names)))
        tmp.replace(self.known_path)


def settings_from_env(env: Mapping[str, str]) -> KumaSettings | None:
    """None si HEPHAESTOS_KUMA_URL est absent ; ValueError si la config est incomplete."""
    url = env.get("HEPHAESTOS_KUMA_URL", "").strip().rstrip("/")
    if not url:
        return None
    base = env.get("HEPHAESTOS_PROBE_BASE_URL", "").strip().rstrip("/")
    if not base:
        raise ValueError("HEPHAESTOS_PROBE_BASE_URL manquant (adresse d'Hephaestos vue par Kuma)")
    parent = env.get("HEPHAESTOS_KUMA_PARENT", "").strip()
    notifications = env.get("HEPHAESTOS_KUMA_NOTIFICATIONS", "")
    return KumaSettings(url, base, int(parent) if parent else None,
                        tuple(int(n) for n in notifications.split(",") if n.strip()))


def setup(app: FastAPI, cfg: KumaSettings | None, data_dir: Path) -> None:
    app.state.kuma = KumaLink(cfg, data_dir) if cfg else None


def schedule_sync(app: FastAPI) -> None:
    """Lance la synchro en tache de fond : le poll de l'agent n'attend jamais Kuma."""
    link: KumaLink | None = app.state.kuma
    if link is None or (link.task is not None and not link.task.done()):
        return
    if link.failed_at is not None and link.clock() - link.failed_at < RETRY_SECONDS:
        return
    link.task = asyncio.create_task(_sync(app, link))


async def _sync(app: FastAPI, link: KumaLink) -> None:
    try:
        if not link.token_path.exists():
            return
        games = {name: cfg for name, cfg in (await app.state.store.registry.all()).items()
                 if cfg.get("status") == "active"}
        known = link.known()
        missing = [build_monitor(link.cfg, f"status/{name}", games[name]["display_name"], GAME_HELP)
                   for name in sorted(games.keys() - known)]
        seen = set(games)
        if app.state.agent_release is not None:
            seen.add(AGENT_KEY)
            if AGENT_KEY not in known:
                missing.append(build_monitor(link.cfg, "agent", "Agent Windows : version", AGENT_HELP))
        if not missing:
            return
        await link.create_missing(link.cfg.url, link.token_path.read_text().strip(), missing)
        link.remember(known | seen)
        link.failed_at = None
        logger.info("kuma : supervision en place pour %s", ", ".join(m["name"] for m in missing))
    except Exception as exc:
        # type seul pour une erreur imprevue : son message pourrait contenir le jeton
        link.failed_at = link.clock()
        reason = str(exc) if isinstance(exc, KumaError) else type(exc).__name__
        logger.warning("kuma : creation des monitors impossible (%s), nouvel essai dans %d min",
                       reason, RETRY_SECONDS // 60)


GAME_HELP = ("Créé par Hephaestos. Rouge si le jeu est tombé ou si sa mise à jour échoue. "
             "Éteint depuis Hephaestos = vert.")
AGENT_HELP = ("Créé par Hephaestos. Rouge si l'agent Windows est en retard : le mettre à jour "
              "depuis le tableau de bord.")


def build_monitor(cfg: KumaSettings, path: str, display_name: str, description: str) -> dict:
    return {
        "type": "json-query", "name": display_name, "active": True, "parent": cfg.parent_id,
        "url": f"{cfg.probe_base_url}/api/public/{path}", "method": "GET",
        "jsonPath": "message", "jsonPathOperator": "contains", "expectedValue": "OK",
        "interval": CHECK_INTERVAL_SECONDS, "retryInterval": CHECK_INTERVAL_SECONDS,
        "maxretries": CHECK_RETRIES, "resendInterval": 0, "timeout": 48, "maxredirects": 10,
        "accepted_statuscodes": ["200-299"], "httpBodyEncoding": "json",
        "ignoreTls": False, "upsideDown": False, "expiryNotification": False,
        "notificationIDList": {str(n): True for n in cfg.notification_ids},
        "conditions": [], "kafkaProducerBrokers": [], "rabbitmqNodes": [],
        "kafkaProducerSaslOptions": {"mechanism": "None"},
        "description": description,
    }


async def create_missing_monitors(url: str, token: str, wanted: list[dict]) -> None:
    """Cree les monitors dont l'URL n'existe pas encore dans Kuma."""
    async with socketio.AsyncSimpleClient() as sio:
        await _connect(sio, url)
        _check(await sio.call("loginByToken", token, timeout=TIMEOUT_SECONDS), "connexion")
        _check(await sio.call("getMonitorList", timeout=TIMEOUT_SECONDS), "lecture")
        existing = {m.get("url") for m in (await _wait_event(sio, "monitorList")).values()}
        for monitor in wanted:
            if monitor["url"] not in existing:
                _check(await sio.call("add", monitor, timeout=TIMEOUT_SECONDS),
                       f"ajout de {monitor['name']}")


async def login(url: str, username: str, password: str, totp: str) -> str:
    """Echange identifiants + code 2FA contre un jeton de session."""
    async with socketio.AsyncSimpleClient() as sio:
        await _connect(sio, url)
        reply = await sio.call("login", {"username": username, "password": password,
                                         "token": totp}, timeout=TIMEOUT_SECONDS)
        if isinstance(reply, dict) and reply.get("tokenRequired"):
            raise KumaError("code 2FA requis")
        return _check(reply, "connexion")["token"]


def _check(reply: object, action: str) -> dict:
    if not isinstance(reply, dict) or not reply.get("ok"):
        detail = reply.get("msg") if isinstance(reply, dict) else "réponse inattendue"
        raise KumaError(f"{action} refusée : {detail}")
    return reply


async def _connect(sio: socketio.AsyncSimpleClient, url: str) -> None:
    """Kuma pose ses ecouteurs APRES la connexion : un message emis avant ce signal est
    perdu sans erreur (constate sur 2.5.11)."""
    await sio.connect(url, transports=["websocket"], wait_timeout=TIMEOUT_SECONDS)
    await _wait_event(sio, "loginRequired", "autoLogin")


async def _wait_event(sio: socketio.AsyncSimpleClient, *names: str) -> dict:
    async with asyncio.timeout(TIMEOUT_SECONDS):
        while True:
            event, *args = await sio.receive()
            if event in names:
                return args[0] if args else {}
