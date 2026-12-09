#!/usr/bin/env bash
# check-host.sh : état de santé rapide de l'hôte, en lecture seule (aucun droit root requis).
# Disque, mémoire, swap, pression, conteneurs malsains ou arrêtés en erreur, sauvegardes,
# usure du SSD si smartd l'a relevée. Code de sortie 1 si un seuil est dépassé.
set -uo pipefail
rc=0
alert() { echo "ALERTE : $*"; rc=1; }

used=$(df --output=pcent / | tail -1 | tr -dc '0-9')
echo "disque / : ${used} %"
[ "$used" -lt 85 ] || alert "disque système au-delà de 85 %"

avail=$(awk '/MemAvailable/ {print int($2/1048576)}' /proc/meminfo)
swap_total=$(awk '/SwapTotal/ {print $2}' /proc/meminfo)
swap_free=$(awk '/SwapFree/ {print $2}' /proc/meminfo)
psi=$(awk '/^some/ {split($3,a,"="); print a[2]}' /proc/pressure/memory)
echo "mémoire disponible : ${avail} Go ; pression mémoire (avg60) : ${psi}"
[ "$avail" -ge 3 ] || alert "moins de 3 Go de mémoire disponible"
if [ "$swap_total" -gt 0 ]; then
  swap_pct=$(( 100 - swap_free * 100 / swap_total ))
  echo "swap utilisé : ${swap_pct} %"
  [ "$swap_pct" -lt 90 ] || alert "swap presque plein"
fi

if command -v docker >/dev/null; then
  echo "conteneurs actifs : $(docker ps -q | wc -l)"
  bad=$(docker ps --filter health=unhealthy --format '{{.Names}}')
  [ -z "$bad" ] || alert "conteneurs malsains : $bad"
  exited=$(docker ps -a --filter status=exited --filter label=com.docker.compose.project \
             --format '{{.Names}} ({{.Status}})' | grep -v 'Exited (0)' || true)
  [ -z "$exited" ] || alert "conteneurs arrêtés en erreur : $exited"
fi

for u in homelab-backup-host homelab-backup-gitlab homelab-restore-test; do
  if systemctl is-failed --quiet "$u.service" 2>/dev/null; then
    alert "$u.service en échec au dernier passage"
  fi
done

for state in /var/lib/smartmontools/*.nvme.state; do
  [ -r "$state" ] || continue
  wear=$(grep -o 'percentage-used = [0-9]*' "$state" | grep -o '[0-9]*$' || true)
  [ -n "$wear" ] && echo "usure SSD (smartd) : ${wear} %"
done

if journalctl -k -b --no-pager 2>/dev/null | grep -q 'blocked for more than'; then
  alert "tâche bloquée signalée dans le journal du noyau depuis le démarrage"
fi
exit $rc
