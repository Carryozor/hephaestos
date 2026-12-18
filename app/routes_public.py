"""Sondes par serveur lues par Uptime Kuma, sans auth (le port n'est expose que sur le
tailnet). Regle commune : un jeu eteint volontairement (ordre "stop" abouti, donc
servers_desired_state == "stopped") n'est pas une panne et ne doit pas alerter ; un
process tombe sans ordre reste signale.
"""
from datetime import UTC, datetime, timedelta

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse

from app.agent_release import is_outdated
from app.freshness import STATE_STALE_SECONDS, is_state_fresh, is_voluntarily_stopped
from app.storage import ORDER_CANCELLED_DETAIL

router = APIRouter(prefix="/api/public")

# Au-dela, un ordre encore "running" ne justifie plus un process absent.
RESTART_GRACE = timedelta(minutes=60)


@router.get("/health/{name}")
async def public_health(request: Request, name: str):
    """200 si le process est up ET que le rapport est frais -- un last_seen perime rend
    le 200 mensonger -- ou si le jeu a ete eteint volontairement."""
    store = request.app.state.store
    if name not in await store.registry.all():
        raise HTTPException(404, "serveur inconnu")
    snap = await store.snapshot()
    if is_voluntarily_stopped(snap, name):
        return {"ok": True, "reason": "arret volontaire"}
    state = snap["servers"].get(name)
    if state is None:
        return _unhealthy("aucun etat rapporte par l'agent")
    last_seen = datetime.fromisoformat(state["last_seen"])
    if datetime.now(UTC) - last_seen > timedelta(seconds=STATE_STALE_SECONDS):
        return _unhealthy(f"etat agent stale (last_seen {state['last_seen']})")
    if not state.get("process_up"):
        return _unhealthy("process serveur down")
    return {"ok": True, "last_seen": state["last_seen"]}


@router.get("/agent")
async def public_agent(request: Request) -> dict:
    """Agent Windows en retard sur la release embarquee = erreur : il est deja reste deux
    mois sur une ancienne version sans que rien ne le montre. Agent muet : autres sondes."""
    release = request.app.state.agent_release
    seen = (await request.app.state.store.get_agent_meta()).get("agent_version")
    if not seen:
        return {"message": "ERREUR - aucun agent Windows vu"}
    if release is None:
        return {"message": f"OK - agent {seen} (pas de version de référence)"}
    if is_outdated(release, seen):
        return {"message": f"ERREUR - agent {seen}, version {release.version} à installer"}
    return {"message": f"OK - agent {seen} à jour"}


@router.get("/status/{name}")
async def public_status(request: Request, name: str) -> dict:
    """Etat lisible pour un monitor Kuma "json-query" (message contient "OK"). Toujours
    200 : Kuma affiche alors le message, en vert comme en rouge. Une mise a jour en
    attente est normale (Hephaestos l'applique seul), seul son echec est une erreur."""
    store = request.app.state.store
    cfg = (await store.registry.all()).get(name)
    if cfg is None:
        raise HTTPException(404, "serveur inconnu")
    snap = await store.snapshot()
    local = (snap["servers"].get(name) or {}).get("buildid")
    public = await request.app.state.steam.public_buildid(cfg["server_appid"])
    return {"message": _status_message(snap, name, local, public)}


def _status_message(snap: dict, name: str, local: str | None, public: str | None) -> str:
    if is_voluntarily_stopped(snap, name):
        return "OK - serveur éteint volontairement"
    state = snap["servers"].get(name)
    if state is None:
        return "ERREUR - aucun état rapporté par l'agent"
    if not is_state_fresh(state, STATE_STALE_SECONDS):
        return "ERREUR - agent Windows muet"
    orders = [o for o in snap["orders"] if o["server"] == name]
    if not state.get("process_up") and _is_restarting(orders):
        return "OK - redémarrage ou mise à jour en cours"
    outdated = bool(local and public and local != public)
    if outdated and _last_update_failed(orders):
        return f"ERREUR - mise à jour échouée ({local} -> {public})"
    if not state.get("process_up"):
        return "ERREUR - serveur tombé"
    if outdated:
        return f"OK - en ligne, mise à jour en attente ({local} -> {public})"
    up_to_date = ", à jour" if local and local == public else ""
    return f"OK - en ligne{up_to_date} (build {local or 'inconnu'})"


def _is_restarting(orders: list[dict]) -> bool:
    """Un ordre qui coupe le process tourne, et pas depuis trop longtemps (agent bloque)."""
    cutoff = datetime.now(UTC) - RESTART_GRACE
    return any(o["status"] == "running" and o["type"] in ("update", "restart")
               and datetime.fromisoformat(o["created"]) > cutoff for o in orders)


def _last_update_failed(orders: list[dict]) -> bool:
    finished = [o for o in orders if o["type"] == "update" and o["status"] in ("done", "failed")
                and o.get("detail") != ORDER_CANCELLED_DETAIL]
    if not finished:
        return False
    return max(finished, key=lambda o: o["created"])["status"] == "failed"


def _unhealthy(reason: str) -> JSONResponse:
    return JSONResponse({"ok": False, "reason": reason}, status_code=503)
