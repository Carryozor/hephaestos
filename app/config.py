from dataclasses import dataclass, field
from pathlib import Path


@dataclass(frozen=True)
class KumaSettings:
    url: str
    probe_base_url: str  # adresse d'Hephaestos vue par Kuma
    parent_id: int | None = None  # groupe Kuma ou ranger les monitors
    notification_ids: tuple[int, ...] = ()


@dataclass(frozen=True)
class Settings:
    agent_token: str
    data_dir: Path
    servers: dict = field(default_factory=dict)  # name -> {display_name, server_appid}
    bepinex_mods: dict = field(default_factory=dict)  # name -> [mod seed dicts], cf. storage_bepinex
    steam_api_key: str | None = None
    alert_webhook: str | None = None  # webhook Discord-compatible notifie sur ordre failed
    kuma: KumaSettings | None = None  # liaison Uptime Kuma (cf. app/kuma.py)
    agent_dir: Path | None = None  # release signee de l'agent (cf. app/agent_release.py)
