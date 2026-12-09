# Incidents et ce que j'ai corrigé

Post-mortems courts des pannes réelles du serveur entre août et décembre 2026. Format : symptôme, cause, correctif, ce que j'en retiens. Les dates sont celles du journal ; les noms d'hôtes et adresses sont retirés.

## 1. Gels complets du serveur : le SSD NVMe (octobre 2026)

- **Symptôme** : le serveur répond au ping mais plus en SSH ni en HTTP. Il faut un redémarrage physique et le journal s'arrête net. Cinq gels entre août et octobre.
- **Diagnostic** : mémoire saine (pas d'OOM). `sar` montre des latences d'écriture de 10 à 90 s presque chaque jour. Le SSD (contrôleur Maxio, gamme grand public) décroche quand il entre en veille profonde (APST). SMART : 15 % d'usure, 8 erreurs d'intégrité.
- **Correctif** : paramètres noyau `nvme_core.default_ps_max_latency_us=0 pcie_aspm=off`, chien de garde matériel (`sp5100_tco`, `RuntimeWatchdogSec=60s`), redémarrage automatique sur panique, kdump pour garder une trace (`scripts/host-stability.sh`).
- **Suite** : un nouveau gel le 23/10 sous forte charge CI (deux à trois pipelines en parallèle, attente disque de 172 ms). Le runner est passé de 4 à 2 tâches simultanées, avec un seul pipeline lourd à la fois. L'usure est passée de 15 % à 32 % entre le 07/10 et le 28/11 : remplacement du SSD décidé.
- **Retenu** : sur du matériel grand public, la gestion d'énergie du stockage est le premier suspect d'un gel sans trace. Une alerte sur l'attente d'écriture (`SSDSature`, seuil 40 ms) prévient avant le gel.

## 2. Mémoire pleine : gels sans panique (novembre 2026)

- **Symptôme** : trois blocages (02/11, 22/11, 23/11) sans panique ni vidage kdump, redémarrage manuel.
- **Cause** : swap de 8 Go plein, mémoire disponible tombée à zéro. Plusieurs constructions d'images, suites de tests et rendus navigateur lancés en même temps, sur fond de GitLab et de bases de données.
- **Correctif** : `earlyoom` ; commandes lourdes lancées par `scripts/run-heavy.sh` (une seule à la fois, départ seulement si au moins 6 Go sont disponibles et la pression mémoire faible, scope systemd plafonné sans swap) ; plafonds `mem_limit` sur les conteneurs.
- **Retenu** : sur un hôte partagé, le problème n'est pas une tâche lourde mais trois en même temps. Un verrou global coûte moins cher qu'une barrette de RAM et règle la cause.

## 3. Un journal de conteneur de 65 à 70 Go (17/11/2026)

- **Symptôme** : le 16/11, disque système à 100 % (une base de recette passe en mode recovery, une autre s'arrête 2 min 30). La cause immédiate, une base de recette passée de 15 à 32 Go, est réglée dans la nuit, mais le disque reste à 90 % le lendemain.
- **Cause** : `/var/lib/docker/containers` pesait 67 Go, dont 65 à 70 Go pour le seul journal `json-file` du conteneur GitLab, sans aucun plafond.
- **Correctif** : journal vidé (disque de 87 % à 73 %), plafond `max-size: 100m`, `max-file: 3` dans le compose de GitLab, puis valeur par défaut pour tout l'hôte dans `host/docker/daemon.json`.
- **Retenu** : la configuration par défaut de Docker ne fait jamais tourner les journaux. Un plafond global dans `daemon.json` dès l'installation, pas après l'incident.

## 4. Jeton OAuth du stockage cloud expiré (23/08/2026)

- **Symptôme** : vidéos illisibles, lectures qui échouent à l'octet 0, alors que la liste des fichiers s'affiche (cache des métadonnées de 1 000 h).
- **Cause** : `invalid_grant` côté rclone. Le client OAuth personnel était en mode « Testing » : Google révoque alors le jeton de rafraîchissement au bout de 7 jours.
- **Correctif** : application OAuth passée en production, `rclone config reconnect`, redémarrage du montage. Test de lecture réelle : `head -c 1000000 <fichier> | wc -c` doit répondre vite.
- **Retenu** : un listing qui marche ne prouve pas qu'on peut lire. Les sondes doivent lire des données, pas seulement des métadonnées.

## 5. Docker arrêté par le redémarrage du montage cloud (03/11/2026)

- **Symptôme** : tous les conteneurs (environ 65) tombent pendant une dizaine de minutes.
- **Cause** : l'unité Docker contenait `Requires=rclone-gdrive.service`. Une mise à jour de rclone a redémarré le montage ; la nouvelle version refuse de monter sur un dossier non vide, or Docker y avait créé deux dossiers vides quand le montage manquait. Le montage a échoué et Docker s'est arrêté avec lui. Le montage avait été redémarré sans que cette dépendance ait été vue.
- **Correctif** : `Requires=` remplacé par `Wants=` + `After=` (`host/docker/override.conf`) ; Jellyfin démarré par une unité dédiée qui attend le montage (`host/systemd/jellyfin-after-mount.service`) ; contrôle « dossier vide » avant le montage.
- **Retenu** : lire `systemctl list-dependencies --reverse` avant de redémarrer un service. Une dépendance forte vers un service réseau fait d'une panne secondaire une panne totale.

## 6. Le reverse proxy perd son adresse au redémarrage (02/11/2026)

- **Symptôme** : après un redémarrage, plus aucun site ne répond pendant environ 40 minutes.
- **Cause** : Traefik a une adresse IP fixe sur un réseau Docker (des outils n'acceptent l'identité transmise par en-tête que depuis cette adresse). Au démarrage, un autre conteneur a obtenu cette adresse par la distribution automatique avant lui ; Traefik n'a pas pu démarrer.
- **Correctif** : réseau recréé avec un `ip_range` qui exclut les adresses fixes ; seules les adresses hors de la plage peuvent être fixées à la main (voir `stacks/traefik/docker-compose.yml`).
- **Retenu** : une adresse fixe dans une plage distribuée automatiquement est une course au démarrage. Après un redémarrage, vérifier d'abord le point d'entrée.

## 7. Copie hors site bloquée 9 jours sans alerte (13 au 22/11/2026)

- **Symptôme** : constaté le 22/11, la copie hors site chiffrée d'une base de production échouait chaque nuit depuis le 13/11.
- **Cause** : verrou restic périmé laissé par un passage interrompu ; chaque nuit, la copie échouait sur ce verrou.
- **Correctif** : `restic unlock` avec les bonnes variables (mot de passe, configuration rclone, cache), puis option `--retry-lock` ; alerte Prometheus sur l'âge de la dernière sauvegarde réussie (`SauvegardeAncienne`, plus de 26 h) ; test de restauration hebdomadaire (`backup/restore-test.sh`).
- **Retenu** : une sauvegarde sans alerte de fraîcheur peut échouer longtemps sans que personne le sache.

## 8. Redémarrages provoqués par un montage réseau figé (30/11 au 08/12/2026)

- **Symptôme** : plusieurs redémarrages en quelques jours, dont un suivi d'un démarrage bloqué jusqu'à intervention manuelle.
- **Cause** : le vidage kdump montre une tâche bloquée plus de 180 s dans un montage sshfs vers un portable qui venait de se déconnecter. Le réglage `kernel.hung_task_panic=1`, posé en octobre pour se remettre seul des gels du SSD, transformait ce simple blocage en panique, donc en redémarrage.
- **Correctif** : `kernel.hung_task_panic=0` (la tâche bloquée est signalée dans le journal du noyau sans faire tomber la machine) ; `softlockup_panic` et le chien de garde restent actifs (`host/sysctl/90-auto-recover.conf`).
- **Retenu** : un réglage de reprise automatique peut aggraver un autre type de panne. Contrepartie acceptée : un gel d'entrées-sorties du SSD ne redémarre plus la machine tout seul ; je le cherche dans `journalctl -k -b -1`.

## 9. Faille PHP exploitée : audit en une soirée (22/10/2026)

- **Contexte** : une faille d'exécution de commandes à distance dans PHP, publiée la veille et déjà exploitée.
- **Audit** : aucun PHP sur l'hôte, dans les conteneurs actifs ni derrière Traefik ; seul Nextcloud embarquait une version vulnérable (il était déjà éteint, mais `restart: always` l'aurait relancé au prochain démarrage).
- **Correctif** : image épinglée sur la branche majeure corrigée (`nextcloud:33-apache`) au lieu de `latest`, conteneur recréé sans démarrage.
- **Retenu** : `latest` empêche de savoir ce qui tourne. Des versions épinglées rendent un audit de ce type rapide.

## Erreurs trouvées en préparant ce dépôt (décembre 2026)

En relisant le journal des sauvegardes pour écrire ce dépôt :

- les sauvegardes nocturnes tournaient sans cache restic (`neither $XDG_CACHE_HOME nor $HOME are defined` sous systemd). Correctif : `CacheDirectory=restic` et `RESTIC_CACHE_DIR` dans les unités ;
- la détection des bases par nom d'image prenait aussi des exportateurs Prometheus et des conteneurs de sauvegarde (« dump postgres ... échoué » chaque nuit). Correctif : label explicite `homelab.backup.engine` ;
- deux échecs nocturnes en un mois venaient d'erreurs 500 ou de délais dépassés du stockage cloud. Correctif : nouvel essai avec attente croissante (`retry` dans `lib-common.sh`).

Ces trois correctifs sont dans `backup/` ; ils sont écrits et vérifiés (`shellcheck`, `bash -n`) mais pas encore déployés sur le serveur.
