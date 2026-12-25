# Mise en ligne

1. Louer un VPS (2 Go de RAM suffisent, Debian 12).
2. Acheter le domaine, faire pointer un enregistrement A vers l'IP du VPS.
3. Installer Docker et le plugin compose.
4. Dans `api/.env` : `BASE_URL=https://ton-domaine.fr`.
5. Depuis `deploy/` : `DOMAIN=ton-domaine.fr docker compose up -d --build`.

Caddy obtient et renouvelle le certificat tout seul dès que le DNS répond.

Sauvegarde : `docker compose exec app tar czf - /app/api/printguest.db` régulièrement.
