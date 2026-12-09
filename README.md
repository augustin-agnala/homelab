# homelab

Infrastructure auto-hébergée de production sur un seul hôte : environ 90 conteneurs derrière Traefik, forge GitLab avec CI, sauvegardes chiffrées surveillées et reprise après sinistre scriptée.

![Docker Compose](https://img.shields.io/badge/Docker_Compose-2496ED?logo=docker&logoColor=white)
![Traefik v3](https://img.shields.io/badge/Traefik-v3-24A1C1)
![restic](https://img.shields.io/badge/backup-restic-0F766E)
![Prometheus](https://img.shields.io/badge/Prometheus-E6522C?logo=prometheus&logoColor=white)

![Architecture du homelab](docs/diagrams/architecture.svg)

> **English summary.** Production self-hosted platform on a single mini PC (about 90 containers): GitLab CE with CI runners, a multi-environment SaaS application, personal services and a Prometheus/Grafana stack, all behind Traefik with Let's Encrypt on segmented Docker networks. Nightly encrypted restic backups are monitored and restore-tested, and an idempotent disaster-recovery script rebuilds the host. Post-mortems are in `docs/incidents.md`.

## Vue d'ensemble

Infrastructure personnelle en production depuis l'été 2026. Elle héberge une forge Git avec sa CI, les environnements dev, staging et prod d'une application SaaS, des services de fichiers, de mots de passe et de médias, et des automatisations. Une seule machine, sans redondance matérielle, sur une connexion résidentielle : la disponibilité repose sur la configuration, les sauvegardes et la supervision.

| Hôte | |
|---|---|
| Processeur | AMD Ryzen 7 8745HS, 8 cœurs, 16 threads, iGPU Radeon (transcodage VAAPI) |
| Mémoire | 32 Go DDR5 |
| Stockage | SSD NVMe 512 Go (système, Docker), disque USB 2 To (médias, archives) |
| Système | Ubuntu 26.04 LTS, Docker Engine + Compose, LXD, KVM/libvirt |
| Réseau | deux interfaces agrégées (bond), domaine chez OVH, IP publique résidentielle |

Ce dépôt contient une sélection représentative des piles Compose, les réglages de l'hôte, les scripts d'exploitation, la chaîne de sauvegarde et de reprise, et les post-mortems.

## Points clés

- **Point d'entrée unique** : Traefik v3 seul à publier 80 et 443, TLS Let's Encrypt, en-têtes de sécurité et compression communs, consoles d'administration derrière authentification, `exposedByDefault: false`.
- **Réseaux segmentés** : réseau frontal `proxy`, une base de données par réseau interne sans route sortante, plages d'adresses fixées.
- **Secrets hors Git** : `.env` en 600 par pile, seuls les modèles `.env.example` sont versionnés.
- **Sauvegardes chiffrées** : restic vers stockage cloud, dumps logiques des bases, sauvegarde applicative GitLab, test de restauration hebdomadaire, alerte de fraîcheur.
- **Reprise idempotente** : `disaster-recovery.sh` répare un hôte incomplet ou reconstruit un hôte réinstallé.
- **Supervision** : Prometheus, Alertmanager, Grafana (disque, mémoire, saturation du SSD, sondes HTTP, certificats, sauvegardes), Netdata en temps réel.
- **Garde-fous** : journaux plafonnés, `mem_limit` par service, `earlyoom`, une commande lourde à la fois, alerte disque à 85 %.

## Architecture

### Réseaux Docker

![Réseaux Docker](docs/diagrams/reseaux-docker.svg)

- Traefik a une adresse fixe hors de la plage distribuée automatiquement, pour éviter toute collision au démarrage.
- Le runner GitLab n'est pas rattaché au réseau `proxy` : le nom public de GitLab doit y résoudre vers Traefik, pas vers le conteneur.
- Les pools d'adresses Docker sont définis à la main dans `daemon.json`, les pools par défaut s'épuisant avec le nombre de piles.

### Sauvegarde et reprise

![Sauvegarde et reprise](docs/diagrams/sauvegarde-reprise.svg)

| | |
|---|---|
| Périmètre | piles Compose et configurations, `/etc`, dumps des bases repérées par le label `homelab.backup.engine`, exports LXD, définitions libvirt, manifestes (paquets, conteneurs, réseau) |
| GitLab | `gitlab-backup` et fichiers de secrets associés, sauvegardés à part |
| Outil | restic (incrémental, dédupliqué, chiffré) par le backend rclone, un dépôt par périmètre |
| Rétention | 7 sauvegardes quotidiennes, priorité CPU et disque minimale |
| Contrôle | horodatage de dernière réussite exposé à Prometheus, alerte au-delà de 26 h ; relecture hebdomadaire de 5 % des données et restauration du dernier instantané dans un dossier jetable |
| Reprise | `disaster-recovery.sh` : sans argument, réinstalle ce qui manque et relance les piles arrêtées ; en mode `restore`, récupère le dernier instantané, remet les configurations absentes sans écraser l'existant, relance Traefik puis les piles et recharge les dumps dans les bases vides |

### Chaîne CI GitLab

![Chaîne CI](docs/diagrams/chaine-ci.svg)

GitLab CE tourne sur le même hôte, sans registry : l'image est construite sur le démon Docker local et déployée directement. Deux runners séparent les niveaux de confiance : les jobs ordinaires n'ont pas accès à Docker, seul le runner des références protégées reçoit le socket. Le déploiement sauvegarde la base avant les migrations, puis remplace les réplicas un par un avec retour arrière automatique si le nouveau n'est pas sain. Exemple : [ci/gitlab-ci.example.yml](ci/gitlab-ci.example.yml).

## Stack

| Domaine | Outils |
|---|---|
| Conteneurs | Docker Engine, Docker Compose, LXD, KVM/libvirt |
| Entrée et TLS | Traefik v3, Let's Encrypt (HTTP-01), DNS OVH par API |
| Forge et CI | GitLab CE, GitLab Runner (executor Docker), gitleaks, Trivy |
| Services | Nextcloud, Vaultwarden, Jellyfin, n8n, LiteLLM, Portainer |
| Supervision | Prometheus, Alertmanager, Grafana, node-exporter, cAdvisor, blackbox-exporter, Netdata |
| Sauvegarde | restic, rclone, timers systemd, `gitlab-backup`, pg_dumpall, mariadb-dump |
| Sécurité | fail2ban, CrowdSec, durcissement SSH, unattended-upgrades |
| Scripts | Bash (shellcheck), Python (API OVH) |

## Démarrage rapide

Prérequis : Ubuntu récent, Docker Engine avec le plugin Compose, un domaine dont les sous-domaines pointent vers l'hôte, ports 80 et 443 redirigés.

```bash
# 1. Hôte
sudo install -m 644 host/docker/daemon.json /etc/docker/daemon.json && sudo systemctl restart docker
sudo ./scripts/harden-host.sh          # fail2ban, CrowdSec, SSH, mises à jour
sudo ./scripts/host-stability.sh       # SSD NVMe, chien de garde, kdump, earlyoom

# 2. DNS : un sous-domaine par service
./scripts/setup-ovh-dns.sh && ovh-dns add gitlab

# 3. Point d'entrée, puis chaque pile
cd stacks/traefik && cp .env.example .env && touch acme.json && chmod 600 .env acme.json
docker compose up -d
cd ../vaultwarden && cp .env.example .env && chmod 600 .env && docker compose up -d

# 4. Sauvegardes
sudo ./backup/install.sh
sudo systemctl start homelab-backup-host.service    # première sauvegarde complète
```

État de l'hôte : `./scripts/check-host.sh`.

## Structure du dépôt

```
.
├── stacks/                 piles Compose (une par service), chacune avec son .env.example
│   ├── traefik/            point d'entrée, middlewares, services de l'hôte (provider fichier)
│   ├── gitlab/             GitLab CE + runner, modèle de config.toml
│   ├── observability/      Prometheus, Alertmanager, Grafana, exportateurs, règles d'alerte
│   ├── nextcloud/  vaultwarden/  jellyfin/  n8n/  llm-gateway/  netdata/  portainer/
├── host/                   réglages de l'hôte
│   ├── docker/             daemon.json (journaux plafonnés, pools d'adresses), override systemd
│   ├── systemd/            montage rclone, démarrage de Jellyfin après le montage
│   └── sysctl/             reprise automatique après blocage du noyau
├── scripts/                ovh-dns.py, setup-ovh-dns.sh, harden-host.sh, host-stability.sh,
│                           run-heavy.sh, check-host.sh
├── backup/                 backup-host.sh, backup-gitlab.sh, restore-test.sh,
│                           disaster-recovery.sh, install.sh, unités systemd
├── ci/                     pipeline GitLab type
└── docs/
    ├── incidents.md        post-mortems
    └── diagrams/           sources Graphviz (.dot) et rendus SVG
```

## Exploitation

Chiffres relevés sur le serveur, datés.

- **91 conteneurs** actifs le 09/12/2026 (environ 20 fin août, 66 début novembre).
- **Sauvegardes nocturnes** en service depuis le 24/10/2026. Du 10/11 au 08/12/2026 : 26 sauvegardes de l'hôte réussies, 4 en échec (erreurs du stockage cloud, blocage restic), 27 sauvegardes GitLab réussies. Durées au 08/12 : 3 min 30 (GitLab), 42 min (hôte).
- **Disque système** ramené de 96 % à 64 % le 27/11/2026 ; journal GitLab plafonné à 300 Mo (65 à 70 Go auparavant).
- **Restauration à un instant précis** de la base de production de l'application SaaS : 38 s sur l'archive réelle (archivage continu des WAL, octobre 2026).
- Incidents traités et documentés dans [docs/incidents.md](docs/incidents.md) : gels du SSD NVMe, saturations mémoire, journal de 70 Go, dépendance systemd arrêtant Docker, collision d'adresses au démarrage.

## État du projet

- En production ; le dépôt présente 10 piles sur plus de 20 (piles propres à l'application SaaS, serveurs de jeu et projets expérimentaux exclus).
- Domaines remplacés par `example.com`, chemins sous `/opt/homelab`, utilisateur `ops`, plages d'adresses fictives (`10.200.0.0/24`, `10.210.0.0/16`).
- Versions d'images épinglées dans le dépôt ; plusieurs services tournent encore en `latest` sur le serveur.
- Bases de Nextcloud isolées sur un réseau interne dans le dépôt ; elles partagent encore le réseau frontal sur le serveur.
- `backup/` : détection des bases par label, cache restic, nouvelles tentatives, test de restauration hebdomadaire et métriques Prometheus sont prêts mais pas encore déployés.
- Restauration complète d'un hôte réinstallé : chaîne restic vérifiée (dépôt, instantanés, rétention), scénario complet non joué de bout en bout.

## Mon rôle

Projet personnel, mené seul : conception, mise en place et exploitation de toute la plateforme, outillage (DNS par API, durcissement, stabilité de l'hôte), chaîne de sauvegarde et de reprise, diagnostic des incidents.

## Licence

Code et configurations sous licence MIT (voir [LICENSE](LICENSE)).
