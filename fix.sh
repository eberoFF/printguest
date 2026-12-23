#!/usr/bin/env bash
set -euo pipefail

cat > api/admin.js <<'EOF'
import 'dotenv/config';
import QRCode from 'qrcode';
import fs from 'node:fs';
import { db, newToken } from './db.js';

const [cmd, ...args] = process.argv.slice(2);

if (cmd === 'new-property') {
  const name = args[0];
  const token = newToken().slice(0, 12);
  const id = db.prepare('INSERT INTO properties(name, token) VALUES(?,?)').run(name, token).lastInsertRowid;
  const url = `${process.env.BASE_URL}/portal/?p=${token}`;
  fs.mkdirSync('qr', { recursive: true });
  await QRCode.toFile(`qr/${id}.png`, url, { width: 800, margin: 2 });
  console.log(`logement ${id} créé\nURL : ${url}\nQR  : qr/${id}.png`);
} else if (cmd === 'new-dongle') {
  const [propertyId, dongleId] = args;
  const key = newToken();
  db.prepare('INSERT INTO dongles(id,property_id,key) VALUES(?,?,?)').run(dongleId, Number(propertyId), key);
  console.log(`dongle ${dongleId} autorisé sur le logement ${propertyId}\nclé : ${key}`);
} else if (cmd === 'revenue') {
  console.log(db.prepare(`SELECT property_id, COUNT(*) n, SUM(amount_cents)/100.0 euros FROM jobs WHERE status='done' GROUP BY property_id`).all());
} else if (cmd === 'failures') {
  console.log(db.prepare(`SELECT id,status,error,created_at FROM jobs WHERE status IN ('failed','refunded') ORDER BY created_at DESC LIMIT 30`).all());
} else {
  console.log('new-property <nom> | new-dongle <propertyId> <dongleId> | revenue | failures');
}
EOF

python3 - <<'PY'
import re, pathlib
p = pathlib.Path('api/server.js')
s = p.read_text()

s = s.replace(
"app.post('/api/jobs', up.single('file'), async (req, res) => {",
"app.post('/api/jobs', up.single('file'), wrap(async (req, res) => {")
s = s.replace(
"""  db.prepare('UPDATE jobs SET stripe_pi=? WHERE id=?').run(pi.id, id);
  res.json({ job_id: id, job_token: jobToken, pages, amount_cents: price.cents, client_secret: pi.client_secret });
});""",
"""  db.prepare('UPDATE jobs SET stripe_pi=? WHERE id=?').run(pi.id, id);
  res.json({ job_id: id, job_token: jobToken, pages, amount_cents: price.cents, client_secret: pi.client_secret });
}));""")

s = s.replace(
"""  const pi = await stripe.paymentIntents.create({
    amount: price.cents, currency: process.env.CURRENCY || 'eur',
    automatic_payment_methods: { enabled: true },
    metadata: { job_id: id }
  });""",
"""  let pi;
  try {
    pi = await stripe.paymentIntents.create({
      amount: price.cents, currency: process.env.CURRENCY || 'eur',
      automatic_payment_methods: { enabled: true },
      metadata: { job_id: id }
    });
  } catch (e) {
    console.error('stripe', e.message);
    db.prepare(`UPDATE jobs SET status='erreur_paiement' WHERE id=?`).run(id);
    return res.status(503).json({ error: 'paiement_indisponible' });
  }""")

s = s.replace(
"app.post('/api/jobs/:id/report', async (req, res) => {",
"app.post('/api/jobs/:id/report', wrap(async (req, res) => {")
s = s.replace(
"""  await refund(j, 'signale_par_voyageur');
  res.json({ ok: true });
});""",
"""  await refund(j, 'signale_par_voyageur');
  res.json({ ok: true });
}));""")

s = s.replace(
"app.post('/api/dongle/jobs/:id/finish', dongleAuth, async (req, res) => {",
"app.post('/api/dongle/jobs/:id/finish', dongleAuth, wrap(async (req, res) => {")
s = s.replace(
"""    await refund(j, req.body.error || 'echec_impression');
  }
  res.json({ ok: true });
});""",
"""    await refund(j, req.body.error || 'echec_impression');
  }
  res.json({ ok: true });
}));""")

s = s.replace(
"const app = express();",
"""const app = express();
const wrap = fn => (req, res, next) => fn(req, res, next).catch(next);""")

s = s.replace(
"app.listen(process.env.PORT",
"""app.use((err, req, res, next) => {
  console.error(err);
  res.status(500).json({ error: 'erreur_interne' });
});

process.on('unhandledRejection', e => console.error('unhandled', e));

app.listen(process.env.PORT""")

p.write_text(s)
print('server.js corrigé')
PY

cat > smoke.sh <<'SMOKE'
#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/api"
PASS=0; FAIL=0
ok(){ echo "  ok   $1"; PASS=$((PASS+1)); }
ko(){ echo "  ECHEC $1"; FAIL=$((FAIL+1)); }

rm -f printguest.db printguest.db-wal printguest.db-shm
node server.js >/tmp/api.log 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null' EXIT
for i in $(seq 1 40); do curl -sf localhost:8080/api/property/x >/dev/null && break; sleep 0.3; done

read -r TOKEN PID <<<"$(node -e "import('./db.js').then(({db,newToken})=>{const t=newToken().slice(0,12);const id=db.prepare('INSERT INTO properties(name,token) VALUES(?,?)').run('test',t).lastInsertRowid;console.log(t,id)})")"
KEY=$(node -e "import('./db.js').then(({db,newToken})=>{const k=newToken();db.prepare('INSERT INTO dongles(id,property_id,key) VALUES(?,?,?)').run('d1',$PID,k);console.log(k)})")

node -e "import('pdf-lib').then(async({PDFDocument})=>{const d=await PDFDocument.create();for(let i=0;i<3;i++)d.addPage();require('fs').writeFileSync('/tmp/t3.pdf',await d.save())})"
node -e "import('pdf-lib').then(async({PDFDocument})=>{const d=await PDFDocument.create();for(let i=0;i<5;i++)d.addPage();require('fs').writeFileSync('/tmp/t5.pdf',await d.save())})"
sleep 0.5

curl -sf localhost:8080/api/property/$TOKEN | grep -q '"free_pages":3' && ok "logement lisible" || ko "logement lisible"

R=$(curl -s -F "file=@/tmp/t3.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs)
echo "$R" | grep -q '"free":true' && ok "3 pages = gratuit" || ko "3 pages = gratuit"

R5=$(curl -s -F "file=@/tmp/t5.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs)
if echo "$R5" | grep -q '"amount_cents":120'; then ok "5 pages = 1,20 EUR (2 facturables)"
elif echo "$R5" | grep -q 'paiement_indisponible'; then echo "  skip 5 pages : clés Stripe absentes du .env"
else ko "5 pages = 1,20 EUR (2 facturables)"; fi

curl -s -F "file=@/tmp/t3.pdf" -F "property_token=inconnu" localhost:8080/api/jobs | grep -q 'logement_inconnu' && ok "token inconnu refusé" || ko "token inconnu refusé"
echo 'pas un pdf' > /tmp/bad.pdf
curl -s -F "file=@/tmp/bad.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs | grep -q 'pdf_invalide' && ok "fichier non-PDF refusé" || ko "fichier non-PDF refusé"

J=$(echo "$R" | node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{const o=JSON.parse(s);console.log(o.job_id+' '+o.job_token)})")
JID=${J% *}; JTOK=${J#* }

curl -s -H "x-dongle-key: $KEY" localhost:8080/api/dongle/next | grep -q "$JID" && ok "le dongle récupère le job" || ko "le dongle récupère le job"
curl -s -H "x-dongle-key: faux" localhost:8080/api/dongle/next | grep -q 'dongle_inconnu' && ok "clé de dongle refusée" || ko "clé de dongle refusée"

curl -s -X POST -H "x-dongle-key: $KEY" -H 'content-type: application/json' -d '{"pages_printed":3}' localhost:8080/api/dongle/jobs/$JID/progress >/dev/null
curl -s -X POST -H "x-dongle-key: $KEY" -H 'content-type: application/json' -d '{"ok":true}' localhost:8080/api/dongle/jobs/$JID/finish >/dev/null
curl -s "localhost:8080/api/jobs/$JID?t=$JTOK" | grep -q '"status":"done"' && ok "job terminé" || ko "job terminé"
curl -s "localhost:8080/api/jobs/$JID?t=faux" | grep -q 'inconnu' && ok "jeton de job exigé" || ko "jeton de job exigé"
curl -s localhost:8080/files/$JID.pdf -o /dev/null -w '%{http_code}' | grep -q 200 && ok "fichier servi" || ko "fichier servi"

kill -0 $SRV 2>/dev/null && ok "serveur toujours vivant" || ko "serveur toujours vivant"

echo; echo "résultat : $PASS ok, $FAIL échec"
echo "--- journal serveur ---"; tail -5 /tmp/api.log
[ $FAIL -eq 0 ]
SMOKE
chmod +x smoke.sh
echo "corrigé"
