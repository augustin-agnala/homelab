#!/usr/bin/env bash
# =============================================================================
# harden-host.sh : durcissement d'un hôte Ubuntu qui expose des services Docker via Traefik.
#   - fail2ban : SSH, échecs d'authentification et scans 404 vus dans le journal Traefik ;
#   - CrowdSec : détection comportementale + liste communautaire, bouncer iptables
#     (chaînes INPUT et DOCKER-USER, sinon le trafic vers les conteneurs lui échappe) ;
#   - SSH : pas de root, essais limités, authentification par clé ;
#   - mises à jour de sécurité automatiques (sans redémarrage automatique).
# Idempotent : un fichier n'est réécrit que si son contenu change, les paquets ne sont
# installés qu'une fois.
# Usage : sudo TRAEFIK_LOG=/opt/homelab/traefik/logs/access.log ./harden-host.sh
# =============================================================================
set -euo pipefail

TRAEFIK_LOG="${TRAEFIK_LOG:-/opt/homelab/traefik/logs/access.log}"
TRUSTED_CIDRS="${TRUSTED_CIDRS:-127.0.0.1/8 ::1}"
SSH_PASSWORD_AUTH="${SSH_PASSWORD_AUTH:-no}"   # yes tant que les clés ne sont pas testées

log() { printf '==> %s\n' "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "à lancer avec sudo" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

pkg() {
  local missing=() p
  for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if [ "${#missing[@]}" -gt 0 ]; then
    apt-get update -qq
    apt-get install -y -qq "${missing[@]}"
  fi
}

write() { # write <fichier> <contenu> : n'écrit que si le contenu change
  local f="$1" content="$2"
  if [ ! -f "$f" ] || [ "$(cat "$f")" != "$content" ]; then
    printf '%s\n' "$content" > "$f"
    log "écrit : $f"
  fi
}

# --- fail2ban ------------------------------------------------------------------
log "fail2ban"
pkg fail2ban
write /etc/fail2ban/jail.d/homelab.local "[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
ignoreip = $TRUSTED_CIDRS
backend  = systemd

[sshd]
enabled  = true
maxretry = 3
bantime  = 2h

[traefik-auth]
enabled  = true
port     = http,https
filter   = traefik-auth
backend  = auto
logpath  = $TRAEFIK_LOG
bantime  = 2h

[traefik-404-scan]
enabled  = true
port     = http,https
filter   = traefik-404-scan
backend  = auto
logpath  = $TRAEFIK_LOG
maxretry = 20
findtime = 5m
bantime  = 6h"

# Journal d'accès Traefik au format JSON : un 401 = échec d'authentification basique.
write /etc/fail2ban/filter.d/traefik-auth.conf '[Definition]
failregex = ^.*"ClientHost":"<HOST>".*"DownstreamStatus":401.*$
ignoreregex ='
write /etc/fail2ban/filter.d/traefik-404-scan.conf '[Definition]
failregex = ^.*"ClientHost":"<HOST>".*"DownstreamStatus":404.*$
ignoreregex = ^.*"RequestPath":"/(favicon\.ico|robots\.txt|sitemap\.xml)".*$'
fail2ban-client -t
systemctl enable --now fail2ban
systemctl reload fail2ban

# --- CrowdSec --------------------------------------------------------------------
log "CrowdSec"
if ! command -v cscli >/dev/null; then
  curl -fsSL https://install.crowdsec.net | sh
fi
pkg crowdsec crowdsec-firewall-bouncer-iptables
for col in crowdsecurity/linux crowdsecurity/sshd crowdsecurity/traefik \
           crowdsecurity/base-http-scenarios crowdsecurity/http-cve; do
  cscli collections install "$col" >/dev/null
done
mkdir -p /etc/crowdsec/acquis.d
write /etc/crowdsec/acquis.d/traefik.yaml "filenames:
  - $TRAEFIK_LOG
labels:
  type: traefik"
BOUNCER_CONF=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
if [ -f "$BOUNCER_CONF" ] && ! grep -q 'DOCKER-USER' "$BOUNCER_CONF"; then
  sed -i 's/^\(\s*\)- INPUT$/\1- INPUT\n\1- DOCKER-USER/' "$BOUNCER_CONF"
fi
systemctl enable --now crowdsec crowdsec-firewall-bouncer
systemctl restart crowdsec crowdsec-firewall-bouncer
# Le bouncer est déjà parti en redémarrages en boucle (clé d'API invalide) sans que rien ne le signale.
sleep 3
if ! systemctl is-active --quiet crowdsec-firewall-bouncer; then
  echo "bouncer inactif : vérifier sa clé d'API (cscli bouncers add ...)" >&2
  exit 1
fi

# --- SSH -------------------------------------------------------------------------
log "SSH"
write /etc/ssh/sshd_config.d/99-hardening.conf "PermitRootLogin no
PasswordAuthentication $SSH_PASSWORD_AUTH
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
MaxSessions 5
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no"
sshd -t
systemctl reload ssh
echo "SSH rechargé : tester une nouvelle connexion AVANT de fermer la session en cours."

# --- Mises à jour de sécurité ----------------------------------------------------------
log "unattended-upgrades"
pkg unattended-upgrades
write /etc/apt/apt.conf.d/20auto-upgrades 'APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";'
# shellcheck disable=SC2016  # ${distro_id} est une variable d'apt, pas du shell
write /etc/apt/apt.conf.d/52homelab-unattended 'Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Automatic-Reboot "false";'
systemctl enable --now unattended-upgrades

# --- Pare-feu ----------------------------------------------------------------------
# UFW n'est volontairement pas activé : Docker insère ses propres règles avant les siennes et
# un UFW actif donnerait une fausse impression de filtrage des ports publiés. Le filtrage
# réel repose sur : seuls 22, 80, 443 et le SSH Git sont publiés ; la box ne redirige que
# 80 et 443 ; CrowdSec bloque aussi dans DOCKER-USER.

log "terminé. Contrôles : fail2ban-client status ; cscli metrics ; cscli decisions list"
