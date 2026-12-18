#!/usr/bin/env bash
# Prepare la release de l'agent : agent/release.json (version + empreintes) et release.sig.
# A relancer apres TOUTE modification de agent/*.ps1 ou known-games.json (la CI le verifie).
# La cle privee ne doit jamais entrer dans le depot, l'image ni le conteneur.
# Usage : HEPHAESTOS_SIGNING_KEY=/chemin/agent.key deploy/sign-agent.sh
set -euo pipefail
KEY=$(realpath "${HEPHAESTOS_SIGNING_KEY:?chemin de la cle privee RSA manquant}")
cd "$(dirname "$0")/../agent"
case "$KEY" in "$(realpath ..)"/*) echo "refus : la cle privee est dans le depot" >&2; exit 1 ;; esac

python3 - <<'PY'
import hashlib, json, re
from pathlib import Path
names = ["hephaestos-agent.ps1", "hephaestos-lib.ps1", "hephaestos-update.ps1", "known-games.json"]
version = re.search(r'HephAgentVersion = "([\d.]+)"', Path(names[0]).read_text()).group(1)
files = {n: hashlib.sha256(Path(n).read_bytes()).hexdigest() for n in names}
Path("release.json").write_text(json.dumps({"version": version, "files": files}, indent=2) + "\n")
print("agent", version)
PY
modulus=$(openssl rsa -in "$KEY" -noout -modulus | cut -d= -f2 | python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read()))' | base64 -w0)
grep -qF "<Modulus>${modulus}</Modulus>" hephaestos-update.ps1 \
  || { echo "refus : cette cle ne correspond pas a la cle publique de hephaestos-update.ps1" >&2; exit 1; }
openssl dgst -sha256 -sign "$KEY" release.json | base64 -w0 > release.sig
