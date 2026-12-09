#!/usr/bin/env bash
# =============================================================================
# install.sh : met en place les sauvegardes (root). Idempotent.
#  1) dossier de configuration /etc/homelab-backup (backup.env, mot de passe restic) ;
#  2) unités systemd (GitLab 02:30, hôte 03:30, test de restauration le dimanche 05:00) ;
#  3) initialisation des dépôts restic.
# La première sauvegarde complète est longue : on la lance à la main ensuite.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=lib-common.sh
. ./lib-common.sh
require_root

CONF_DIR="$(dirname "$CONFIG_FILE")"
install -d -m 700 "$CONF_DIR"
[ -f "$CONFIG_FILE" ] || install -m 600 backup.env.example "$CONFIG_FILE"

if [ ! -s "$RESTIC_PASSWORD_FILE" ]; then
  umask 077
  openssl rand -base64 32 > "$RESTIC_PASSWORD_FILE"
  log "mot de passe restic généré dans $RESTIC_PASSWORD_FILE"
  warn "copier ce fichier dans le gestionnaire de mots de passe ET hors de la machine :"
  warn "sans lui, aucune restauration n'est possible."
fi

[ -r "$RCLONE_CONFIG" ] || die "configurer d'abord le remote rclone dans $RCLONE_CONFIG (rclone config --config $RCLONE_CONFIG)"

INSTALL_DIR="$(pwd)"
for unit in systemd/*.service systemd/*.timer; do
  sed "s#@INSTALL_DIR@#$INSTALL_DIR#g" "$unit" > "/etc/systemd/system/$(basename "$unit")"
done
systemctl daemon-reload
systemctl enable --now homelab-backup-gitlab.timer homelab-backup-host.timer homelab-restore-test.timer

check_prereqs
ensure_repo "$REPO_HOST"
ensure_repo "$REPO_GITLAB"

systemctl list-timers 'homelab-*' --no-pager
log "installation terminée. Première sauvegarde : systemctl start homelab-backup-host.service"
