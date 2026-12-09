#!/usr/bin/env bash
# =============================================================================
# run-heavy.sh : lance une commande lourde (build d'image, suite de tests, encodage...)
# sans risquer de figer l'hôte partagé.
#   - une seule commande lourde à la fois sur toute la machine (verrou) ;
#   - départ seulement si la mémoire disponible et la pression mémoire le permettent ;
#   - pause tant que le SSD est saturé (attente moyenne par écriture trop haute) ;
#   - exécution dans un scope systemd plafonné en mémoire, sans swap.
# Règles posées après plusieurs gels par saturation mémoire et disque (novembre 2026).
# Usage : run-heavy.sh docker build -t app .
#         HEAVY_MEM=6G run-heavy.sh npm run build
# =============================================================================
set -uo pipefail
[ "$#" -gt 0 ] || { echo "usage : $0 commande [args...]" >&2; exit 2; }

MIN_AVAIL_GB="${MIN_AVAIL_GB:-6}"     # mémoire disponible minimale au départ
MAX_PSI="${MAX_PSI:-5}"               # pression mémoire « some avg60 » maximale
MAX_AWAIT_MS="${MAX_AWAIT_MS:-40}"    # attente moyenne par écriture SSD maximale
DISK="${DISK:-nvme0n1}"
HEAVY_MEM="${HEAVY_MEM:-4G}"
LOCK="${RUN_HEAVY_LOCK:-/run/lock/run-heavy.lock}"

mem_ok() {
  local avail psi
  avail=$(awk '/MemAvailable/ {print int($2/1048576)}' /proc/meminfo)
  psi=$(awk '/^some/ {split($3,a,"="); print int(a[2])}' /proc/pressure/memory)
  if [ "$avail" -ge "$MIN_AVAIL_GB" ] && [ "$psi" -lt "$MAX_PSI" ]; then
    return 0
  fi
  echo "[run-heavy] mémoire ${avail} Go, pression ${psi} : attente 30 s" >&2
  return 1
}

disk_ok() {
  # Deux relevés de /proc/diskstats à 2 s d'intervalle : ms passées à écrire / écritures terminées.
  local w1 t1 w2 t2 n await
  read -r w1 t1 < <(awk -v d="$DISK" '$3==d {print $8, $11}' /proc/diskstats)
  [ -n "${w1:-}" ] || return 0
  sleep 2
  read -r w2 t2 < <(awk -v d="$DISK" '$3==d {print $8, $11}' /proc/diskstats)
  n=$(( w2 - w1 )); [ "$n" -gt 0 ] || n=1
  await=$(( (t2 - t1) / n ))
  if [ "$await" -lt "$MAX_AWAIT_MS" ]; then
    return 0
  fi
  echo "[run-heavy] SSD saturé (${await} ms par écriture) : attente 20 s" >&2
  return 1
}

exec 9>"$LOCK"
if ! flock -n 9; then
  echo "[run-heavy] une commande lourde tourne déjà : j'attends mon tour" >&2
  flock 9
fi
until mem_ok; do sleep 30; done
until disk_ok; do sleep 20; done

exec systemd-run --user --scope --quiet \
  -p MemoryMax="$HEAVY_MEM" -p MemorySwapMax=0 -p CPUWeight=50 -- "$@"
