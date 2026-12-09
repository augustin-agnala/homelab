#!/usr/bin/env bash
# setup-ovh-dns.sh : installe l'outil ovh-dns (venv Python dédié + commande ~/bin/ovh-dns).
# Aucune clé dans ce script : elles sont lues dans l'environnement ou dans ~/.ovh.conf.
# Clés à créer sur https://eu.api.ovh.com/createToken/ avec les droits GET/POST/DELETE
# limités à /domain/zone/<zone>/* (principe du moindre privilège).
set -euo pipefail

TOOLS_DIR="${TOOLS_DIR:-$HOME/.local/share/ovh-dns}"
BIN_DIR="${BIN_DIR:-$HOME/bin}"
SRC="$(cd "$(dirname "$0")" && pwd)/ovh-dns.py"

python3 -m venv "$TOOLS_DIR/venv"
"$TOOLS_DIR/venv/bin/pip" install --quiet --upgrade pip ovh
install -m 755 "$SRC" "$TOOLS_DIR/ovh-dns.py"

mkdir -p "$BIN_DIR"
cat > "$BIN_DIR/ovh-dns" <<WRAP
#!/usr/bin/env bash
exec "$TOOLS_DIR/venv/bin/python" "$TOOLS_DIR/ovh-dns.py" "\$@"
WRAP
chmod 755 "$BIN_DIR/ovh-dns"

if [ ! -f "$HOME/.ovh.conf" ] && [ -z "${OVH_APPLICATION_KEY:-}" ]; then
  umask 077
  cat > "$HOME/.ovh.conf" <<'CONF'
[default]
endpoint=ovh-eu

[ovh-eu]
application_key=<a-remplir>
application_secret=<a-remplir>
consumer_key=<a-remplir>
CONF
  echo "Modèle créé : $HOME/.ovh.conf (chmod 600). Renseigner les trois clés puis : ovh-dns list"
else
  "$BIN_DIR/ovh-dns" list
fi
