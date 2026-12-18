"""Relie Hephaestos a Uptime Kuma : demande les identifiants et enregistre le jeton.

Usage : docker exec -it <conteneur> python kuma-login.py
Le mot de passe et le code 2FA ne sont ni affiches ni conserves.
"""
import asyncio
import getpass
import os
import sys
from pathlib import Path

from app import kuma


def main() -> int:
    cfg = kuma.settings_from_env(os.environ)
    if cfg is None:
        print("HEPHAESTOS_KUMA_URL n'est pas configure.", file=sys.stderr)
        return 1
    username = input("Utilisateur Kuma : ").strip()
    password = getpass.getpass("Mot de passe Kuma : ")
    totp = input("Code 2FA (vide si desactive) : ").strip()
    try:
        token = asyncio.run(kuma.login(cfg.url, username, password, totp))
    except Exception as exc:
        reason = exc if isinstance(exc, kuma.KumaError) else type(exc).__name__
        print(f"Echec : {reason}", file=sys.stderr)
        return 1
    path = Path(os.environ.get("HEPHAESTOS_DATA_DIR", "/data")) / kuma.TOKEN_FILE
    path.unlink(missing_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        f.write(token)
    print("Hephaestos est relie a Kuma. Les nouveaux jeux y seront ajoutes automatiquement.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
