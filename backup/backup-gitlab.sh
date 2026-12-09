#!/usr/bin/env bash
# =============================================================================
# backup-gitlab.sh : sauvegarde quotidienne de GitLab CE.
#  1) gitlab-backup create : dépôts, base, uploads, CI (archive applicative) ;
#  2) gitlab.rb + gitlab-secrets.json : hors de l'archive, indispensables à la restauration ;
#  3) restic vers le stockage cloud, rétention 7 jours.
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")" || exit 1
# shellcheck source=lib-common.sh
. ./lib-common.sh

require_root
check_prereqs
exec 9>/run/lock/homelab-backup.lock
flock -w 3600 9 || die "une autre sauvegarde tourne depuis plus d'une heure"

GLDIR="$HOMELAB_ROOT/gitlab"
WORK="$STAGING/gitlab"
STAMP="$(date '+%F_%H%M%S')"
rm -rf "$WORK"
mkdir -p "$WORK/etc-gitlab"

docker inspect gitlab >/dev/null 2>&1 || die "conteneur gitlab introuvable"
log "===== sauvegarde GitLab ($STAMP) ====="

# Pas de -t : le timer systemd n'a pas de terminal.
docker exec gitlab gitlab-backup create STRATEGY=copy CRON=1 \
  || { write_metric gitlab 0; die "gitlab-backup create en échec"; }

install -m 600 "$GLDIR/config/gitlab.rb"           "$WORK/etc-gitlab/"
install -m 600 "$GLDIR/config/gitlab-secrets.json" "$WORK/etc-gitlab/"
cp -a "$GLDIR/docker-compose.yml" "$WORK/"
echo "$STAMP" > "$WORK/backup-stamp.txt"

ensure_repo "$REPO_GITLAB"
retry restic -r "$REPO_GITLAB" backup --tag gitlab --tag "$STAMP" --retry-lock 10m \
  "$WORK" "$GLDIR/data/backups" \
  || { write_metric gitlab 0; die "restic backup en échec"; }

apply_retention "$REPO_GITLAB"
# Les archives locales ne servent plus une fois dans restic (backup_keep_time = 1 jour côté GitLab).
find "$GLDIR/data/backups" -maxdepth 1 -name '*_gitlab_backup.tar' -mtime +1 -delete
rm -rf "$WORK"
write_metric gitlab 1
log "===== sauvegarde GitLab terminée ====="
