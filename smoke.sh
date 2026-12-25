#!/usr/bin/env bash
set -uo pipefail
export DB_PATH=printguest-test.db
cd "$(dirname "$0")/api"
PASS=0; FAIL=0
ok(){ echo "  ok   $1"; PASS=$((PASS+1)); }
ko(){ echo "  ECHEC $1"; FAIL=$((FAIL+1)); }

rm -f "$DB_PATH" "$DB_PATH-wal" "$DB_PATH-shm"
node server.js >/tmp/api.log 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null; rm -f "$DB_PATH" "$DB_PATH-wal" "$DB_PATH-shm" /tmp/t3.pdf /tmp/t5.pdf /tmp/bad.pdf' EXIT
for i in $(seq 1 40); do curl -s -o /dev/null localhost:8080/ && break; sleep 0.2; done

read -r TOKEN PID <<<"$(node -e "import('./db.js').then(({db,newToken})=>{const t=newToken().slice(0,12);const id=db.prepare('INSERT INTO properties(name,token) VALUES(?,?)').run('test',t).lastInsertRowid;console.log(t,id)})")"
KEY=$(node -e "import('./db.js').then(({db,newToken})=>{const k=newToken();db.prepare('INSERT INTO dongles(id,property_id,key) VALUES(?,?,?)').run('d1',$PID,k);console.log(k)})")

node -e "import('pdf-lib').then(async({PDFDocument})=>{const d=await PDFDocument.create();for(let i=0;i<3;i++)d.addPage();require('fs').writeFileSync('/tmp/t3.pdf',await d.save())})"
node -e "import('pdf-lib').then(async({PDFDocument})=>{const d=await PDFDocument.create();for(let i=0;i<5;i++)d.addPage();require('fs').writeFileSync('/tmp/t5.pdf',await d.save())})"
sleep 0.3

curl -sf localhost:8080/api/property/$TOKEN | grep -q '"free_pages":0' && ok "logement lisible" || ko "logement lisible"
R=$(curl -s -F "file=@/tmp/t3.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs)
echo "$R" | grep -q '"amount_cents":200' && ok "3 pages = 2,00 EUR" || ko "3 pages = 2,00 EUR"
R5=$(curl -s -F "file=@/tmp/t5.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs)
if echo "$R5" | grep -q '"amount_cents":300'; then ok "5 pages = 3,00 EUR"
elif echo "$R5" | grep -q 'paiement_indisponible'; then echo "  skip 5 pages : clés Stripe absentes"
else ko "5 pages = 3,00 EUR"; fi

curl -s -F "file=@/tmp/t3.pdf" -F "property_token=inconnu" localhost:8080/api/jobs | grep -q 'logement_inconnu' && ok "token inconnu refusé" || ko "token inconnu refusé"
echo 'pas un pdf' > /tmp/bad.pdf
curl -s -F "file=@/tmp/bad.pdf" -F "property_token=$TOKEN" localhost:8080/api/jobs | grep -q 'pdf_invalide' && ok "fichier non-PDF refusé" || ko "fichier non-PDF refusé"

J=$(echo "$R" | node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{const o=JSON.parse(s);console.log(o.job_id+' '+o.job_token)})")
JID=${J% *}; JTOK=${J#* }
node -e "import('./db.js').then(({db,now})=>{db.prepare(\"UPDATE jobs SET status='paid',paid_at=? WHERE id=?\").run(now(),'$JID')})"

curl -s -H "x-dongle-key: $KEY" localhost:8080/api/dongle/next | grep -q "$JID" && ok "le dongle récupère le job" || ko "le dongle récupère le job"
curl -s -H "x-dongle-key: faux" localhost:8080/api/dongle/next | grep -q 'dongle_inconnu' && ok "clé de dongle refusée" || ko "clé de dongle refusée"
curl -s localhost:8080/files/$JID.pdf -o /dev/null -w '%{http_code}' | grep -q 401 && ok "fichier protégé sans clé (401)" || ko "fichier protégé sans clé (401)"
curl -s -H "x-dongle-key: $KEY" localhost:8080/files/$JID.pdf -o /dev/null -w '%{http_code}' | grep -q 200 && ok "fichier servi au dongle (200)" || ko "fichier servi au dongle (200)"
curl -sI localhost:8080/portal/ | grep -iq 'content-security-policy' && ok "CSP actif sur /portal/" || ko "CSP actif sur /portal/"

curl -s -X POST -H "x-dongle-key: $KEY" -H 'content-type: application/json' -d '{"pages_printed":3}' localhost:8080/api/dongle/jobs/$JID/progress >/dev/null
curl -s -X POST -H "x-dongle-key: $KEY" -H 'content-type: application/json' -d '{"ok":true}' localhost:8080/api/dongle/jobs/$JID/finish >/dev/null
curl -s "localhost:8080/api/jobs/$JID?t=$JTOK" | grep -q '"status":"done"' && ok "job terminé" || ko "job terminé"
curl -s "localhost:8080/api/jobs/$JID?t=faux" | grep -q 'inconnu' && ok "jeton de job exigé" || ko "jeton de job exigé"
kill -0 $SRV 2>/dev/null && ok "serveur toujours vivant" || ko "serveur toujours vivant"

echo; echo "résultat : $PASS ok, $FAIL échec"
echo "--- journal serveur ---"; tail -5 /tmp/api.log
[ $FAIL -eq 0 ]
