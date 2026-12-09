#!/usr/bin/env bash
# =============================================================================
# disaster-recovery.sh : reprise d'activité idempotente.
#
# Principe : réconcilier l'état réel avec l'état voulu. Chaque passage ne touche qu'à ce
# qui manque ou est arrêté ; on peut le relancer autant de fois que nécessaire.
#   logiciel manquant         -> installé
#   configuration absente     -> remise depuis la sauvegarde (jamais d'écrasement)
#   réseau Docker manquant    -> créé (Traefik d'abord)
#   pile arrêtée ou disparue  -> docker compose up -d
#   base vide                 -> dump restauré (mode restore uniquement)
#   instance LXD / réseau ou VM libvirt manquants -> réimportés ou redéfinis
#
# Modes :
#   ./disaster-recovery.sh                         réparation locale (défaut)
#   RESTORE_CONFIRM=yes ./disaster-recovery.sh restore
#                                                  serveur réinstallé : tout revient du cloud
#   ./disaster-recovery.sh packages|docker|lxd|libvirt|db   étape seule
#   DRY_RUN=1 ./disaster-recovery.sh ...           affiche sans rien changer
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")" || exit 1
# shellcheck source=lib-common.sh
. ./lib-common.sh
require_root

MODE="${1:-repair}"
RESTORE_DIR="${RESTORE_DIR:-/var/tmp/dr-restore}"
DUMPS="$RESTORE_DIR$STAGING/host"

run() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    log "(simulation) $*"
  else
    "$@"
  fi
}

ensure_packages() {
  log "[packages] contrôle des logiciels"
  local need=() c
  for c in restic rclone jq; do command -v "$c" >/dev/null || need+=("$c"); done
  if [ "${#need[@]}" -gt 0 ]; then
    run apt-get update -qq
    run apt-get install -y "${need[@]}" || warn "[packages] apt en échec"
  fi
  if ! command -v docker >/dev/null; then
    log "[packages] installation de Docker (dépôt officiel)"
    run sh -c 'curl -fsSL https://get.docker.com | sh' || warn "[packages] Docker en échec"
  fi
  if [ -f ../host/docker/daemon.json ] && [ ! -f /etc/docker/daemon.json ]; then
    run install -D -m 644 ../host/docker/daemon.json /etc/docker/daemon.json
    run systemctl restart docker
  fi
}

restore_from_cloud() {
  [ "${RESTORE_CONFIRM:-}" = yes ] || die "mode restore : relancer avec RESTORE_CONFIRM=yes"
  check_prereqs
  log "[restore] récupération du dernier instantané"
  run rm -rf "$RESTORE_DIR"
  run mkdir -p "$RESTORE_DIR"
  retry restic -r "$REPO_HOST" restore latest --target "$RESTORE_DIR" || die "[restore] restic restore en échec"
  # On ne remet que ce qui manque : une configuration présente n'est jamais écrasée.
  if [ ! -d "$HOMELAB_ROOT" ] && [ -d "$RESTORE_DIR$HOMELAB_ROOT" ]; then
    run cp -a "$RESTORE_DIR$HOMELAB_ROOT" "$HOMELAB_ROOT"
  fi
  if [ -z "$(ls -A /etc/netplan 2>/dev/null)" ] && [ -d "$RESTORE_DIR/etc/netplan" ]; then
    run cp -a "$RESTORE_DIR/etc/netplan/." /etc/netplan/
    run netplan apply
  fi
}

ensure_docker_stacks() {
  command -v docker >/dev/null || { warn "[docker] Docker absent"; return; }
  log "[docker] réconciliation des piles"
  # Traefik en premier : il crée le réseau partagé « proxy » dont dépendent les autres piles.
  if [ -f "$HOMELAB_ROOT/traefik/docker-compose.yml" ]; then
    (cd "$HOMELAB_ROOT/traefik" && run docker compose up -d) || warn "[docker] traefik en échec"
  fi
  local f d
  for f in "$HOMELAB_ROOT"/*/docker-compose.yml; do
    [ -f "$f" ] || continue
    d="$(dirname "$f")"
    [ "$(basename "$d")" = traefik ] && continue
    # Une pile peut être volontairement arrêtée : fichier .disabled dans son dossier.
    [ -e "$d/.disabled" ] && { log "[docker] $(basename "$d") désactivée, ignorée"; continue; }
    (cd "$d" && run docker compose up -d --remove-orphans) || warn "[docker] $(basename "$d") en échec"
  done
}

restore_db_dumps() {
  [ -d "$DUMPS/db" ] || { log "[db] aucun dump à restaurer"; return; }
  local gz c engine tables
  for gz in "$DUMPS"/db/*.sql.gz; do
    [ -f "$gz" ] || continue
    c="$(basename "$gz" .sql.gz)"
    docker inspect "$c" >/dev/null 2>&1 || { warn "[db] $c absent, ignoré"; continue; }
    engine="$(docker inspect --format '{{index .Config.Labels "homelab.backup.engine"}}' "$c")"
    case "$engine" in
      postgres)
        tables="$(docker exec "$c" sh -c 'psql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-postgres}" -Atc "select count(*) from information_schema.tables where table_schema='"'"'public'"'"'"')"
        if [ "${tables:-0}" -gt 0 ]; then log "[db] $c contient déjà des tables, on n'y touche pas"; continue; fi
        log "[db] restauration de $c"
        gzip -dc "$gz" | run docker exec -i "$c" sh -c 'psql -q -U "${POSTGRES_USER:-postgres}" -d postgres' \
          || warn "[db] $c en échec" ;;
      mariadb|mysql)
        tables="$(docker exec "$c" sh -c 'mariadb -N -uroot -p"$MARIADB_ROOT_PASSWORD" -e "select count(*) from information_schema.tables where table_schema=\"$MARIADB_DATABASE\""')"
        if [ "${tables:-0}" -gt 0 ]; then log "[db] $c contient déjà des tables, on n'y touche pas"; continue; fi
        log "[db] restauration de $c"
        gzip -dc "$gz" | run docker exec -i "$c" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"' \
          || warn "[db] $c en échec" ;;
    esac
  done
}

ensure_lxd() {
  command -v lxc >/dev/null || return 0
  local inst exp
  for inst in $LXD_INSTANCES; do
    if lxc info "$inst" >/dev/null 2>&1; then
      [ "$(lxc list "$inst" -c s --format csv)" = RUNNING ] || run lxc start "$inst"
    else
      exp="$DUMPS/lxd/${inst}.tar.gz"
      if [ -f "$exp" ]; then
        run lxc import "$exp" && run lxc start "$inst"
      else
        warn "[lxd] $inst manquant et aucun export trouvé"
      fi
    fi
  done
}

ensure_libvirt() {
  command -v virsh >/dev/null || return 0
  local xml n
  for xml in "$DUMPS"/libvirt/net-*.xml; do
    [ -f "$xml" ] || continue
    n="$(basename "$xml" .xml)"; n="${n#net-}"
    virsh net-info "$n" >/dev/null 2>&1 && continue
    run virsh net-define "$xml" && run virsh net-autostart "$n" && run virsh net-start "$n"
  done
  for xml in "$DUMPS"/libvirt/vm-*.xml; do
    [ -f "$xml" ] || continue
    n="$(basename "$xml" .xml)"; n="${n#vm-}"
    virsh dominfo "$n" >/dev/null 2>&1 && continue
    # Seule la définition revient : les disques des VM de lab se recréent par leurs scripts.
    run virsh define "$xml" || warn "[libvirt] $n : disque absent, à recréer"
  done
}

log "===== reprise d'activité : mode $MODE ====="
case "$MODE" in
  repair)   ensure_packages; ensure_docker_stacks; ensure_lxd; ensure_libvirt ;;
  restore)  ensure_packages; restore_from_cloud; ensure_docker_stacks
            log "attente du démarrage des bases (60 s)"; sleep 60
            restore_db_dumps; ensure_lxd; ensure_libvirt ;;
  packages) ensure_packages ;;
  docker)   ensure_docker_stacks ;;
  db)       restore_db_dumps ;;
  lxd)      ensure_lxd ;;
  libvirt)  ensure_libvirt ;;
  *)        die "mode inconnu : $MODE" ;;
esac
log "===== reprise terminée ====="
