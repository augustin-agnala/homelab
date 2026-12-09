#!/usr/bin/env bash
# =============================================================================
# restore-test.sh : test de restauration hebdomadaire (une sauvegarde non testée n'existe pas).
#  1) restic check sur un échantillon des données (lecture réelle depuis le cloud) ;
#  2) restauration du dernier instantané de l'hôte dans un dossier jetable ;
#  3) contrôles : dumps gzip lisibles et non vides, fichiers de configuration présents,
#     âge de l'instantané < 26 h ;
#  4) écriture du résultat pour Prometheus, puis effacement du dossier.
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")" || exit 1
# shellcheck source=lib-common.sh
. ./lib-common.sh

require_root
check_prereqs
exec 9>/run/lock/homelab-backup.lock
flock -w 3600 9 || die "une sauvegarde tourne depuis plus d'une heure"

TARGET="$(mktemp -d /var/tmp/restore-test.XXXXXX)"
trap 'rm -rf "$TARGET"' EXIT
fail=0
check() { if "$@"; then log "OK : $*"; else err "KO : $*"; fail=1; fi; }

log "===== test de restauration ====="
check retry restic -r "$REPO_HOST" check --read-data-subset=5%

# Âge du dernier instantané (restic snapshots --json : champ time en RFC 3339).
last="$(restic -r "$REPO_HOST" snapshots --latest 1 --json | python3 -c \
  'import json,sys; s=json.load(sys.stdin); print(s[-1]["time"] if s else "")')"
if [ -n "$last" ]; then
  age=$(( $(date +%s) - $(date -d "$last" +%s) ))
  check test "$age" -lt $((26 * 3600))
else
  err "aucun instantané dans $REPO_HOST"; fail=1
fi

retry restic -r "$REPO_HOST" restore latest --target "$TARGET" \
  --include "$STAGING/host" --include /etc/fstab --include "$HOMELAB_ROOT/traefik" \
  || { err "restauration impossible"; fail=1; }

n=0
while IFS= read -r -d '' dump; do
  n=$((n + 1))
  check gzip -t "$dump"
  check test "$(gzip -dc "$dump" | head -c 4096 | wc -c)" -gt 0
done < <(find "$TARGET$STAGING/host/db" -name '*.sql.gz' -print0 2>/dev/null)
log "$n dump(s) contrôlé(s)"
check test "$n" -gt 0
check test -s "$TARGET/etc/fstab"
check test -s "$TARGET$HOMELAB_ROOT/traefik/docker-compose.yml"

if [ "$fail" -eq 0 ]; then
  write_metric restore_test 1
  log "===== test de restauration réussi ====="
else
  write_metric restore_test 0
  die "test de restauration en échec"
fi
