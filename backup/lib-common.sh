#!/usr/bin/env bash
# lib-common.sh : configuration et fonctions partagées par les scripts de sauvegarde et de reprise.
# À sourcer : . "$(dirname "$0")/lib-common.sh"
# shellcheck disable=SC2034  # variables utilisées par les scripts qui sourcent ce fichier

CONFIG_FILE="${CONFIG_FILE:-/etc/homelab-backup/backup.env}"
if [ -r "$CONFIG_FILE" ]; then
  # shellcheck source=/dev/null
  . "$CONFIG_FILE"
fi

export HOMELAB_ROOT="${HOMELAB_ROOT:-/opt/homelab}"
export HOMELAB_USER="${HOMELAB_USER:-ops}"
export REPO_HOST="${REPO_HOST:-rclone:cloud-backup:homelab-backups/host}"
export REPO_GITLAB="${REPO_GITLAB:-rclone:cloud-backup:homelab-backups/gitlab}"
export RCLONE_CONFIG="${RCLONE_CONFIG:-/etc/homelab-backup/rclone.conf}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-/etc/homelab-backup/restic-password}"
# Sous systemd, ni HOME ni XDG_CACHE_HOME ne sont définis : sans cache explicite, restic
# relit les index depuis le cloud à chaque passage (constaté dans le journal, nov. 2026).
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/var/cache/restic}"
KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-0}"
LXD_INSTANCES="${LXD_INSTANCES:-}"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node-exporter/textfile}"
STAGING="${STAGING:-/var/tmp/homelab-backup}"

log()  { printf '%s [+] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [!] %s\n' "$(date '+%F %T')" "$*" >&2; }
err()  { printf '%s [x] %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { err "$*"; exit 1; }

require_root() { [ "$(id -u)" -eq 0 ] || die "À lancer en root (sudo)."; }

check_prereqs() {
  local c
  for c in restic rclone docker; do
    command -v "$c" >/dev/null || die "$c manquant"
  done
  [ -r "$RCLONE_CONFIG" ] || die "configuration rclone introuvable : $RCLONE_CONFIG"
  [ -s "$RESTIC_PASSWORD_FILE" ] || die "mot de passe restic introuvable : $RESTIC_PASSWORD_FILE (lancer install.sh)"
  mkdir -p "$RESTIC_CACHE_DIR"
}

# Relance une commande avec attente croissante : le stockage cloud renvoie parfois des 500
# ou des délais dépassés (deux échecs nocturnes sur un mois pour cette seule raison).
retry() {
  local tries="${RETRY_TRIES:-3}" delay="${RETRY_DELAY:-60}" n=1
  until "$@"; do
    if [ "$n" -ge "$tries" ]; then
      return 1
    fi
    warn "échec (tentative $n/$tries), nouvel essai dans ${delay} s : $*"
    sleep "$delay"
    n=$((n + 1))
    delay=$((delay * 2))
  done
}

# Initialise un dépôt restic s'il n'existe pas (idempotent).
ensure_repo() {
  local repo="$1"
  if restic -r "$repo" cat config >/dev/null 2>&1; then
    return 0
  fi
  log "initialisation du dépôt restic $repo"
  restic -r "$repo" init
}

apply_retention() {
  local repo="$1" args=(--keep-daily "$KEEP_DAILY")
  if [ "$KEEP_WEEKLY" -gt 0 ]; then
    args+=(--keep-weekly "$KEEP_WEEKLY")
  fi
  log "rétention ${args[*]} + prune sur $repo"
  retry restic -r "$repo" forget "${args[@]}" --prune --retry-lock 10m \
    || warn "forget/prune en échec sur $repo (sera refait au prochain passage)"
}

# Écrit l'horodatage de la dernière réussite pour Prometheus (node-exporter, collector textfile).
write_metric() {
  local job="$1" status="$2" f
  mkdir -p "$TEXTFILE_DIR"
  f="$TEXTFILE_DIR/homelab_backup_${job}.prom"
  {
    echo "# HELP homelab_backup_last_run_status 1 si le dernier passage a réussi."
    echo "# TYPE homelab_backup_last_run_status gauge"
    echo "homelab_backup_last_run_status{job_name=\"$job\"} $status"
    if [ "$status" = 1 ]; then
      echo "# HELP homelab_backup_last_success_timestamp_seconds Date de la dernière réussite."
      echo "# TYPE homelab_backup_last_success_timestamp_seconds gauge"
      echo "homelab_backup_last_success_timestamp_seconds{job_name=\"$job\"} $(date +%s)"
    fi
  } > "$f.tmp"
  # On garde l'ancien horodatage de réussite si ce passage a échoué.
  if [ "$status" = 0 ] && [ -f "$f" ]; then
    grep '^homelab_backup_last_success' "$f" >> "$f.tmp" || true
  fi
  mv "$f.tmp" "$f"
}
