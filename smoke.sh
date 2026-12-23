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
