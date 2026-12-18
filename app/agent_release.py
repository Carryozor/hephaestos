"""Release de l'agent Windows embarquee dans l'image (agent/release.json signe hors ligne).

Le backend la transporte sans pouvoir la modifier : l'agent verifie lui-meme la signature
(agent/hephaestos-update.ps1). Ici on ne controle que la coherence, pour ne pas proposer une
mise a jour que l'agent refuserait.
"""
import base64
import hashlib
import json
import logging
import re
from dataclasses import dataclass
from pathlib import Path

logger = logging.getLogger(__name__)

AGENT_SERVER = "_agent"  # "serveur" des ordres qui visent l'agent lui-meme
SELF_UPDATE_MIN_VERSION = (2, 5, 0)


@dataclass(frozen=True)
class AgentRelease:
    version: str
    payload: dict


def version_tuple(raw: str | None) -> tuple[int, ...] | None:
    """"2.1.0" -> (2, 1, 0) ; None si le format ne ressemble pas à une version."""
    if not re.fullmatch(r"\d+(\.\d+){0,3}", raw or ""):
        return None
    return tuple(int(p) for p in (raw or "").split("."))


def load(agent_dir: Path | None) -> AgentRelease | None:
    """None si absente ou incoherente (arbre de dev modifie sans re-signature)."""
    if agent_dir is None:
        return None
    try:
        manifest = (agent_dir / "release.json").read_bytes()
        data = json.loads(manifest)
        files = {}
        for name, expected in data["files"].items():
            content = (agent_dir / name).read_bytes()
            if hashlib.sha256(content).hexdigest() != expected:
                raise ValueError(f"empreinte incorrecte : {name}")
            files[name] = base64.b64encode(content).decode()
        signature = (agent_dir / "release.sig").read_text().strip()
        if version_tuple(data["version"]) is None:
            raise ValueError("version illisible")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        logger.warning("release de l'agent inutilisable, mise a jour a distance desactivee : %s", exc)
        return None
    return AgentRelease(data["version"], {
        "manifest_b64": base64.b64encode(manifest).decode(),
        "signature_b64": signature,
        "files": files,
    })


def is_outdated(release: AgentRelease | None, seen: str | None) -> bool:
    """Vrai si la version rapportee est connue et plus ancienne que la release."""
    current = version_tuple(seen)
    wanted = version_tuple(release.version) if release else None
    return current is not None and wanted is not None and current < wanted
