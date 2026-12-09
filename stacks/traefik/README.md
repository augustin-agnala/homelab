# Traefik

Point d'entrée unique : ports 80 et 443, redirection HTTP vers HTTPS, certificats Let's Encrypt, en-têtes de sécurité et compression sur tous les routeurs.

Mise en route :

```bash
cp .env.example .env && chmod 600 .env
touch acme.json && chmod 600 acme.json
htpasswd -nB admin > dynamic/users.htpasswd
docker compose up -d
```

Le réseau `proxy` est créé par cette pile ; les autres piles le déclarent en `external: true`.
Les adresses `10.200.0.2` à `10.200.0.127` sont hors de la plage automatique : on peut y fixer des conteneurs sans risque de collision au redémarrage.
