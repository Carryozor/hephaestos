"""Sondes par serveur lues par Uptime Kuma, sans auth (le port n'est expose que sur le
tailnet). Regle commune : un jeu eteint volontairement (ordre "stop" abouti, donc
servers_desired_state == "stopped") n'est pas une panne et ne doit pas alerter ; un
process tombe sans ordre reste signale.
"""
from datetime import UTC, datetime, timedelta

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse

from app.freshness import STATE_STALE_SECONDS

router = APIRouter(prefix="/api/public")


def is_voluntarily_stopped(snap: dict, name: str) -> bool:
    """Vrai si le dernier ordre abouti est un arret ET que le process ne tourne pas : un
    jeu relance a la main sur l'hote Windows est de nouveau surveille."""
    state = snap["servers"].get(name) or {}
    desired = snap.get("servers_desired_state", {}).get(name)
    return desired == "stopped" and not state.get("process_up")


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


@router.get("/update/{name}", response_class=PlainTextResponse)
async def public_update(request: Request, name: str) -> str:
    """Etat de mise a jour en texte court, a surveiller par mot-cle "OK:". Toujours 200 :
    Kuma affiche le debut du corps quand le mot-cle manque, donc l'alerte porte les builds."""
    store, steam = request.app.state.store, request.app.state.steam
    cfg = (await store.registry.all()).get(name)
    if cfg is None:
        raise HTTPException(404, "serveur inconnu")
    snap = await store.snapshot()
    if is_voluntarily_stopped(snap, name):
        return "OK: arret volontaire"
    local = (snap["servers"].get(name) or {}).get("buildid")
    if not local:
        return "INCONNU: build local non rapporte"
    public = await steam.public_buildid(cfg["server_appid"])
    if not public:
        return "INCONNU: build public indisponible"
    if local == public:
        return f"OK: a_jour (build {local})"
    return f"MAJ_dispo build {local} -> {public}"


def _unhealthy(reason: str) -> JSONResponse:
    return JSONResponse({"ok": False, "reason": reason}, status_code=503)
