#!/usr/bin/env bash
# =============================================================================
# host-stability.sh : réglages de stabilité d'un mini PC à SSD NVMe grand public.
# Contexte : gels complets (ping OK, plus rien d'autre) dus au contrôleur du SSD qui
# décrochait en veille profonde (APST). Voir docs/incidents.md.
#   1) paramètres noyau : APST et ASPM désactivés ;
#   2) chien de garde matériel + reprise automatique sur panique (host/sysctl) ;
#   3) kdump pour garder une trace du prochain blocage ;
#   4) earlyoom : tue le plus gros processus avant que la mémoire pleine ne fige la machine.
# Idempotent. Effet complet après redémarrage.
# =============================================================================
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "à lancer avec sudo" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
PARAMS="nvme_core.default_ps_max_latency_us=0 pcie_aspm=off"
export DEBIAN_FRONTEND=noninteractive

# 1) GRUB : ajoute les paramètres s'ils manquent (copie de sauvegarde datée).
if ! grep -q 'nvme_core.default_ps_max_latency_us=0' /etc/default/grub; then
  cp /etc/default/grub "/etc/default/grub.bak-$(date +%F)"
  sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"/GRUB_CMDLINE_LINUX_DEFAULT=\"\1 $PARAMS\"/" /etc/default/grub
  update-grub
  echo "GRUB mis à jour : redémarrage nécessaire."
fi

# 2) Chien de garde matériel (AMD : sp5100_tco) piloté par systemd, et réglages sysctl.
echo sp5100_tco > /etc/modules-load.d/watchdog.conf
mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nRuntimeWatchdogSec=60s\nRebootWatchdogSec=10min\n' \
  > /etc/systemd/system.conf.d/watchdog.conf
install -m 644 "$HERE/../host/sysctl/90-auto-recover.conf" /etc/sysctl.d/90-auto-recover.conf
sysctl -p /etc/sysctl.d/90-auto-recover.conf

# 3) kdump (vidages dans /var/crash) et 4) earlyoom.
for p in kdump-tools earlyoom; do
  dpkg -s "$p" >/dev/null 2>&1 || apt-get install -y -qq "$p"
done
systemctl enable --now earlyoom

echo "Fait. Après un gel : journalctl -k -b -1 | grep -i 'blocked for more than' ; ls /var/crash"
