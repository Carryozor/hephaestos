import logging
import time
from pathlib import Path

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

from app import (
    __version__,
    agent_release,
    kuma,
    metrics,
    routes_admin,
    routes_agent,
    routes_agent_update,
    routes_auth,
    routes_bepinex,
    routes_deploy,
    routes_files,
    routes_public,
    routes_setup,
    routes_users,
)
from app.config import Settings
from app.steam import SteamBuildIds
from app.storage import Store

logger = logging.getLogger(__name__)

STATIC_DIR = Path(__file__).parent / "static"
HEALTH_SUCCESS_TTL_SECONDS = 5.0
HEALTH_FAILURE_TTL_SECONDS = 1.0

SECURITY_HEADERS = {
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": "frame-ancestors 'none'; base-uri 'self'; object-src 'none'",
}


def create_app(settings: Settings, http_client: httpx.AsyncClient | None = None) -> FastAPI:
    # Pas de documentation interactive ni de schema OpenAPI exposes (surface d'attaque inutile).
    app = FastAPI(title="Hephaestos", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings

    @app.middleware("http")
    async def security_headers(request: Request, call_next):
        # Pas de script-src/default-src : app.js utilise des onclick inline.
        response = await call_next(request)
        for key, value in SECURITY_HEADERS.items():
            response.headers[key] = value
        return response

    app.state.store = Store(settings.data_dir / "state.json")
    app.state.store.registry.seed_if_empty(settings.servers)
    app.state.store.bepinex.seed_missing(settings.bepinex_mods)
    app.state.http_client = http_client or httpx.AsyncClient()
    app.state.steam = SteamBuildIds(app.state.http_client)
    app.state.agent_release = agent_release.load(settings.agent_dir)
    kuma.setup(app, settings.kuma, settings.data_dir)
    app.include_router(routes_admin.router)
    app.include_router(routes_deploy.router)
    app.include_router(routes_files.router)
    app.include_router(routes_bepinex.router)
    app.include_router(routes_agent.router)
    app.include_router(routes_agent_update.router)
    app.include_router(routes_auth.router)
    app.include_router(routes_users.router)
    app.include_router(routes_setup.router)
    app.include_router(routes_public.router)
    app.include_router(metrics.router)
    app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")

    # /api/health est public : sans cache, chaque appel relit et parse tout le state.json
    # sous le verrou global. Succes servi 5 s ; echec 1 s seulement (retour a la
    # normale visible vite). Horloge injectable (tests) via app.state.health_clock.
    app.state.health_clock = time.monotonic
    health_cache: dict = {"until": 0.0, "ok": True}

    @app.get("/api/health")
    async def health():
        """Liveness + lisibilite du state.json : un fichier illisible/corrompu = 503."""
        now = app.state.health_clock()
        if now >= health_cache["until"]:
            try:
                await app.state.store.snapshot()
            except Exception:
                logger.exception("health : lecture du state.json impossible")
                health_cache.update(ok=False, until=now + HEALTH_FAILURE_TTL_SECONDS)
            else:
                health_cache.update(ok=True, until=now + HEALTH_SUCCESS_TTL_SECONDS)
        if not health_cache["ok"]:
            return JSONResponse({"ok": False, "reason": "state.json illisible"}, status_code=503)
        return {"ok": True}

    @app.get("/api/version")
    async def version():
        return {"version": __version__}

    @app.get("/")
    async def index():
        return FileResponse(STATIC_DIR / "index.html")

    return app
