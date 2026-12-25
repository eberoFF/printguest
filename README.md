# PrintGuest

Portail web (PWA) + API + agent dongle Linux/CUPS pour impression payante à la page en location courte durée (Brother HL-L2400D/DWE + Radxa X4).

## Reprendre le projet

    git clone https://github.com/eberoFF/printguest.git
    cd printguest/api && npm install && cp .env.example .env
    # Renseigner STRIPE_PK, STRIPE_SECRET, STRIPE_WEBHOOK_SECRET

- API : `cd api && node server.js`
- Webhooks Stripe : `stripe listen --forward-to localhost:8080/webhook --events payment_intent.succeeded`
- Nouveau logement : `cd api && node admin.js new-property "Nom" && node admin.js new-dongle 1 dongle-01`
- Tests : `./smoke.sh`
- Déploiement VPS : voir `deploy/README.md`
