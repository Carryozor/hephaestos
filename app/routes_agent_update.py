"""Mise a jour de l'agent Windows depuis l'interface (admin uniquement)."""
from fastapi import APIRouter, Depends, HTTPException, Request

from app.agent_release import AGENT_SERVER, SELF_UPDATE_MIN_VERSION, is_outdated, version_tuple
from app.auth import require_admin_role
from app.storage import OrderConflict

router = APIRouter(prefix="/api/agent-update", dependencies=[Depends(require_admin_role)])


@router.post("", status_code=201)
async def update_agent(request: Request) -> dict:
    store = request.app.state.store
    release = request.app.state.agent_release
    if release is None:
        raise HTTPException(409, "aucune version d'agent signee dans cette installation")
    seen = (await store.get_agent_meta()).get("agent_version")
    current = version_tuple(seen)
    if current is None:
        raise HTTPException(409, "version de l'agent inconnue")
    if not is_outdated(release, seen):
        raise HTTPException(409, f"agent deja a jour ({seen})")
    if current < SELF_UPDATE_MIN_VERSION:
        raise HTTPException(409, f"agent {seen} trop ancien pour se mettre a jour seul : "
                                 "installer une fois les fichiers a la main")
    try:
        return await store.add_order(AGENT_SERVER, "update_agent", author=request.state.user["username"],
                                     reject_if=lambda o: True)
    except OrderConflict:
        raise HTTPException(409, "mise a jour de l'agent deja en attente") from None
