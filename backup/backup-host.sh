#!/usr/bin/env bash
# =============================================================================
# backup-host.sh : sauvegarde quotidienne, incrémentale et chiffrée de l'hôte (restic).
#
# Complète mais légère : configurations, piles Docker, dumps des bases, exports LXD,
# définitions libvirt, manifestes système. On exclut ce qui se reconstruit ou se
# retélécharge (médias, images de VM, caches, node_modules, données brutes de bases).
#
# Lancé en root par homelab-backup-host.timer. Verrou anti-chevauchement.
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")" || exit 1
# shellcheck source=lib-common.sh
. ./lib-common.sh

require_root
check_prereqs
exec 9>/run/lock/homelab-backup.lock
flock -w 3600 9 || die "une autre sauvegarde tourne depuis plus d'une heure"

STAMP="$(date '+%F_%H%M%S')"
WORK="$STAGING/host"
rm -rf "$WORK"
mkdir -p "$WORK"/{db,lxd,libvirt,system}
log "===== sauvegarde de l'hôte ($STAMP) ====="

# --- 1) Dumps logiques des bases ---------------------------------------------
# Les bases sont repérées par un label explicite (homelab.backup.engine) et non plus par le
# nom de l'image : l'ancienne détection prenait aussi les exportateurs Prometheus et les
# conteneurs de sauvegarde dont l'image contient « postgres », et signalait de faux échecs.
dump_ok=0; dump_ko=0
while read -r name engine; do
  [ -n "$name" ] || continue
  case "$engine" in
    postgres)
      if docker exec "$name" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' \
          | gzip > "$WORK/db/${name}.sql.gz"; then
        dump_ok=$((dump_ok + 1))
      else
        warn "dump postgres $name en échec"; dump_ko=$((dump_ko + 1))
      fi ;;
    mariadb|mysql)
      if docker exec "$name" sh -c 'exec mariadb-dump --all-databases --single-transaction -uroot -p"$MARIADB_ROOT_PASSWORD"' \
          | gzip > "$WORK/db/${name}.sql.gz"; then
        dump_ok=$((dump_ok + 1))
      else
        warn "dump mariadb $name en échec"; dump_ko=$((dump_ko + 1))
      fi ;;
    *) warn "moteur inconnu '$engine' pour $name" ;;
  esac
done < <(docker ps --filter label=homelab.backup.engine \
           --format '{{.Names}} {{.Label "homelab.backup.engine"}}')
log "dumps : $dump_ok réussis, $dump_ko en échec"

# --- 2) Exports LXD (facultatif) ---------------------------------------------
if command -v lxc >/dev/null; then
  for inst in $LXD_INSTANCES; do
    log "export LXD : $inst"
    lxc export "$inst" "$WORK/lxd/${inst}.tar.gz" --optimized-storage 2>/dev/null \
      || warn "export LXD $inst en échec"
  done
  lxc list --format yaml > "$WORK/lxd/lxc-list.yaml" 2>/dev/null || true
fi

# --- 3) Définitions libvirt (XML seulement, jamais les disques) ---------------
if command -v virsh >/dev/null; then
  while read -r vm; do
    [ -n "$vm" ] && virsh dumpxml "$vm" > "$WORK/libvirt/vm-${vm}.xml"
  done < <(virsh list --all --name 2>/dev/null)
  while read -r net; do
    [ -n "$net" ] && virsh net-dumpxml "$net" > "$WORK/libvirt/net-${net}.xml"
  done < <(virsh net-list --all --name 2>/dev/null)
fi

# --- 4) Manifestes système (servent à la reprise) -----------------------------
apt-mark showmanual > "$WORK/system/packages-manual.txt" 2>/dev/null || true
docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' > "$WORK/system/docker-ps.txt"
docker network ls --format '{{.Name}}\t{{.Driver}}' > "$WORK/system/docker-networks.txt"
ip -br address > "$WORK/system/ip-addr.txt"
ip route > "$WORK/system/ip-route.txt"
systemctl list-unit-files --state=enabled --no-pager > "$WORK/system/enabled-units.txt" || true
crontab -l -u "$HOMELAB_USER" > "$WORK/system/crontab.txt" 2>/dev/null || true
echo "$STAMP" > "$WORK/system/backup-stamp.txt"

# --- 5) Envoi restic ----------------------------------------------------------
ensure_repo "$REPO_HOST"
log "envoi vers $REPO_HOST"
retry restic -r "$REPO_HOST" backup \
  --tag host --tag "$STAMP" \
  --retry-lock 10m \
  --exclude-caches \
  --exclude-file ./excludes.txt \
  --exclude "$HOMELAB_ROOT/gitlab/data" \
  --exclude "$HOMELAB_ROOT/gitlab/logs" \
  "$WORK" \
  /etc \
  "$HOMELAB_ROOT" \
  || { write_metric host 0; die "restic backup en échec"; }

# --- 6) Rétention, métrique, ménage ------------------------------------------
apply_retention "$REPO_HOST"
rm -rf "$WORK"
if [ "$dump_ko" -gt 0 ]; then
  write_metric host 0
  die "sauvegarde envoyée mais $dump_ko dump(s) en échec"
fi
write_metric host 1
log "===== sauvegarde de l'hôte terminée ====="
