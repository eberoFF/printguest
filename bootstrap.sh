#!/usr/bin/env bash
set -euo pipefail

cat > .gitignore <<'EOF'
node_modules/
.env
files/
qr/
*.db
*.db-wal
*.db-shm
EOF

cat > api/package.json <<'EOF'
{
  "name": "printguest-api",
  "version": "1.0.0",
  "type": "module",
  "scripts": { "start": "node server.js" },
  "dependencies": {
    "better-sqlite3": "^11.3.0",
    "dotenv": "^16.4.5",
    "express": "^4.21.0",
    "multer": "^1.4.5-lts.1",
    "pdf-lib": "^1.17.1",
    "qrcode": "^1.5.4",
    "stripe": "^16.12.0"
  }
}
EOF

cat > api/.env.example <<'EOF'
PORT=8080
BASE_URL=http://localhost:8080
STRIPE_PK=pk_test_xxx
STRIPE_SECRET=sk_test_xxx
STRIPE_WEBHOOK_SECRET=whsec_xxx
CURRENCY=eur
MAX_UPLOAD_MB=15
JOB_TTL_MIN=15
AUTO_REFUND_MIN=5
EOF

cat > api/db.js <<'EOF'
import Database from 'better-sqlite3';
import crypto from 'node:crypto';

export const db = new Database('printguest.db');
db.pragma('journal_mode = WAL');

db.exec(`
CREATE TABLE IF NOT EXISTS properties(
  id INTEGER PRIMARY KEY, name TEXT NOT NULL, token TEXT UNIQUE NOT NULL,
  price_first_cents INTEGER NOT NULL DEFAULT 100,
  price_next_cents  INTEGER NOT NULL DEFAULT 20,
  min_cents INTEGER NOT NULL DEFAULT 100,
  free_pages INTEGER NOT NULL DEFAULT 3,
  max_pages INTEGER NOT NULL DEFAULT 30,
  active INTEGER NOT NULL DEFAULT 1);
CREATE TABLE IF NOT EXISTS jobs(
  id TEXT PRIMARY KEY, property_id INTEGER NOT NULL,
  status TEXT NOT NULL, pages INTEGER NOT NULL, amount_cents INTEGER NOT NULL,
  file_path TEXT, stripe_pi TEXT, job_token TEXT UNIQUE NOT NULL,
  pages_printed INTEGER NOT NULL DEFAULT 0, error TEXT,
  created_at INTEGER NOT NULL, paid_at INTEGER, claimed_at INTEGER, finished_at INTEGER);
CREATE TABLE IF NOT EXISTS dongles(
  id TEXT PRIMARY KEY, property_id INTEGER NOT NULL, key TEXT UNIQUE NOT NULL,
  last_seen INTEGER, status TEXT);
CREATE INDEX IF NOT EXISTS idx_jobs_status ON jobs(status);
`);

export const newToken = () => crypto.randomBytes(24).toString('hex');
export const now = () => Math.floor(Date.now() / 1000);
EOF

cat > api/pricing.js <<'EOF'
export function priceFor(p, pages) {
  if (pages > p.max_pages) return { ok: false, reason: 'trop_de_pages' };
  const billable = Math.max(0, pages - p.free_pages);
  if (billable === 0) return { ok: true, cents: 0 };
  let cents = p.price_first_cents + (billable - 1) * p.price_next_cents;
  cents = Math.max(cents, p.min_cents);
  return { ok: true, cents };
}
EOF

cat > api/server.js <<'EOF'
import 'dotenv/config';
import express from 'express';
import multer from 'multer';
import Stripe from 'stripe';
import { PDFDocument } from 'pdf-lib';
import fs from 'node:fs';
import path from 'node:path';
import { db, newToken, now } from './db.js';
import { priceFor } from './pricing.js';

const stripe = new Stripe(process.env.STRIPE_SECRET);
const app = express();
const up = multer({ storage: multer.memoryStorage(), limits: { fileSize: (Number(process.env.MAX_UPLOAD_MB) || 15) * 1024 * 1024 } });
const FILES = path.resolve('files');
fs.mkdirSync(FILES, { recursive: true });

app.use('/portal', express.static(path.resolve('../portal')));

app.post('/webhook', express.raw({ type: 'application/json' }), (req, res) => {
  let ev;
  try {
    ev = stripe.webhooks.constructEvent(req.body, req.headers['stripe-signature'], process.env.STRIPE_WEBHOOK_SECRET);
  } catch (e) { return res.status(400).send(`bad signature: ${e.message}`); }
  if (ev.type === 'payment_intent.succeeded') {
    const jobId = ev.data.object.metadata.job_id;
    db.prepare(`UPDATE jobs SET status='paid', paid_at=? WHERE id=? AND status='awaiting_payment'`).run(now(), jobId);
  }
  res.json({ received: true });
});

app.use(express.json());

app.get('/api/property/:token', (req, res) => {
  const p = db.prepare('SELECT name,price_first_cents,price_next_cents,min_cents,free_pages,max_pages FROM properties WHERE token=? AND active=1').get(req.params.token);
  if (!p) return res.status(404).json({ error: 'inconnu' });
  res.json({ ...p, pk: process.env.STRIPE_PK });
});

app.post('/api/jobs', up.single('file'), async (req, res) => {
  const prop = db.prepare('SELECT * FROM properties WHERE token=? AND active=1').get(req.body.property_token || '');
  if (!prop) return res.status(404).json({ error: 'logement_inconnu' });
  if (!req.file) return res.status(400).json({ error: 'fichier_manquant' });

  let pages;
  try {
    const doc = await PDFDocument.load(req.file.buffer, { ignoreEncryption: false });
    pages = doc.getPageCount();
    if (pages < 1) throw new Error('vide');
  } catch { return res.status(422).json({ error: 'pdf_invalide_ou_protege' }); }

  const price = priceFor(prop, pages);
  if (!price.ok) return res.status(422).json({ error: price.reason, max_pages: prop.max_pages });

  const id = newToken().slice(0, 16);
  const jobToken = newToken();
  const dest = path.join(FILES, `${id}.pdf`);
  fs.writeFileSync(dest, req.file.buffer);

  if (price.cents === 0) {
    db.prepare(`INSERT INTO jobs(id,property_id,status,pages,amount_cents,file_path,job_token,created_at,paid_at)
                VALUES(?,?,?,?,?,?,?,?,?)`).run(id, prop.id, 'paid', pages, 0, dest, jobToken, now(), now());
    return res.json({ job_id: id, job_token: jobToken, pages, amount_cents: 0, free: true });
  }

  db.prepare(`INSERT INTO jobs(id,property_id,status,pages,amount_cents,file_path,job_token,created_at)
              VALUES(?,?,?,?,?,?,?,?)`).run(id, prop.id, 'awaiting_payment', pages, price.cents, dest, jobToken, now());

  const pi = await stripe.paymentIntents.create({
    amount: price.cents, currency: process.env.CURRENCY || 'eur',
    automatic_payment_methods: { enabled: true },
    metadata: { job_id: id }
  });
  db.prepare('UPDATE jobs SET stripe_pi=? WHERE id=?').run(pi.id, id);
  res.json({ job_id: id, job_token: jobToken, pages, amount_cents: price.cents, client_secret: pi.client_secret });
});

app.get('/api/jobs/:id', (req, res) => {
  const j = db.prepare('SELECT id,status,pages,pages_printed,amount_cents FROM jobs WHERE id=? AND job_token=?')
    .get(req.params.id, req.query.t || '');
  if (!j) return res.status(404).json({ error: 'inconnu' });
  res.json(j);
});

app.post('/api/jobs/:id/report', async (req, res) => {
  const j = db.prepare('SELECT * FROM jobs WHERE id=? AND job_token=?').get(req.params.id, req.body.job_token || '');
  if (!j) return res.status(404).json({ error: 'inconnu' });
  await refund(j, 'signale_par_voyageur');
  res.json({ ok: true });
});

function dongleAuth(req, res, next) {
  const d = db.prepare('SELECT * FROM dongles WHERE key=?').get(req.header('x-dongle-key') || '');
  if (!d) return res.status(401).json({ error: 'dongle_inconnu' });
  req.dongle = d;
  db.prepare('UPDATE dongles SET last_seen=? WHERE id=?').run(now(), d.id);
  next();
}

app.get('/api/dongle/next', dongleAuth, (req, res) => {
  const j = db.prepare(`SELECT * FROM jobs WHERE property_id=? AND status='paid' ORDER BY paid_at LIMIT 1`).get(req.dongle.property_id);
  if (!j) return res.json({ job: null });
  db.prepare(`UPDATE jobs SET status='printing', claimed_at=? WHERE id=?`).run(now(), j.id);
  res.json({ job: { id: j.id, url: `${process.env.BASE_URL}/files/${j.id}.pdf`, pages: j.pages } });
});

app.post('/api/dongle/jobs/:id/progress', dongleAuth, (req, res) => {
  db.prepare(`UPDATE jobs SET pages_printed=? WHERE id=?`).run(Number(req.body.pages_printed) || 0, req.params.id);
  res.json({ ok: true });
});

app.post('/api/dongle/jobs/:id/finish', dongleAuth, async (req, res) => {
  const j = db.prepare('SELECT * FROM jobs WHERE id=?').get(req.params.id);
  if (!j) return res.status(404).json({ error: 'inconnu' });
  if (req.body.ok) {
    db.prepare(`UPDATE jobs SET status='done', finished_at=?, pages_printed=? WHERE id=?`).run(now(), j.pages, j.id);
  } else {
    db.prepare(`UPDATE jobs SET status='failed', error=?, finished_at=? WHERE id=?`).run(String(req.body.error || ''), now(), j.id);
    await refund(j, req.body.error || 'echec_impression');
  }
  res.json({ ok: true });
});

app.post('/api/dongle/status', dongleAuth, (req, res) => {
  db.prepare('UPDATE dongles SET status=? WHERE id=?').run(JSON.stringify(req.body || {}), req.dongle.id);
  res.json({ ok: true, server_time: now() });
});

app.get('/files/:id.pdf', (req, res) => {
  const j = db.prepare('SELECT file_path FROM jobs WHERE id=?').get(req.params.id);
  if (!j || !j.file_path) return res.status(404).end();
  res.sendFile(path.resolve(j.file_path));
});

async function refund(j, reason) {
  if (!j.stripe_pi || j.status === 'refunded') return;
  try { await stripe.refunds.create({ payment_intent: j.stripe_pi }); } catch (e) { console.error('refund', e.message); }
  db.prepare(`UPDATE jobs SET status='refunded', error=?, finished_at=? WHERE id=?`).run(reason, now(), j.id);
}

setInterval(() => {
  const limit = now() - (Number(process.env.JOB_TTL_MIN) || 15) * 60;
  for (const j of db.prepare(`SELECT * FROM jobs WHERE status='awaiting_payment' AND created_at < ?`).all(limit)) {
    db.prepare(`UPDATE jobs SET status='expired' WHERE id=?`).run(j.id);
    if (j.file_path) fs.rmSync(j.file_path, { force: true });
  }
  const autoLimit = now() - (Number(process.env.AUTO_REFUND_MIN) || 5) * 60;
  for (const j of db.prepare(`SELECT * FROM jobs WHERE status='printing' AND claimed_at < ?`).all(autoLimit)) refund(j, 'aucune_sortie_papier');
  const purge = now() - 2 * 3600;
  for (const j of db.prepare(`SELECT * FROM jobs WHERE finished_at < ? AND file_path IS NOT NULL`).all(purge)) {
    fs.rmSync(j.file_path, { force: true });
    db.prepare('UPDATE jobs SET file_path=NULL WHERE id=?').run(j.id);
  }
}, 60_000);

app.listen(process.env.PORT || 8080, () => console.log('api prête sur', process.env.PORT || 8080));
EOF

cat > api/admin.js <<'EOF'
import 'dotenv/config';
import QRCode from 'qrcode';
import fs from 'node:fs';
import { db, newToken } from './db.js';

const [cmd, ...args] = process.argv;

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

cat > portal/index.html <<'EOF'
<!doctype html>
<html lang="fr"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#111111">
<title>Impression</title>
<link rel="stylesheet" href="app.css">
<script src="https://js.stripe.com/v3/"></script>
</head><body>
<header><span id="prop">Impression</span><button id="lang">FR</button></header>
<main>
  <section id="s0">
    <h1>Imprimer un document</h1>
    <p class="muted" id="tarif"></p>
    <p class="rule" id="offert" hidden></p>
    <button class="drop" id="pick">Choisir un fichier</button>
    <button class="sec" id="shoot">Prendre une photo</button>
    <input type="file" id="file" accept="application/pdf" hidden>
    <input type="file" id="cam" accept="image/*" capture="environment" hidden>
    <p class="note">PDF uniquement · <span id="max">30</span> pages maximum<br>Fichiers supprimés après 2 h</p>
  </section>
  <section id="s1" hidden>
    <button class="back" data-go="0">← Retour</button>
    <div class="chip"><span id="fname"></span><span class="muted" id="npages"></span></div>
    <div class="row"><span>1re page</span><span id="p1"></span></div>
    <div class="row"><span>Pages suivantes</span><span id="p2"></span></div>
    <div class="row tot"><span>Total</span><span id="ptot"></span></div>
    <button class="cta" id="pay">Payer</button>
  </section>
  <section id="s2" hidden>
    <button class="back" data-go="1">← Retour</button>
    <div id="paybox"></div>
    <p class="note">Paiement par Stripe. Aucune donnée de carte stockée.</p>
  </section>
  <section id="s3" hidden>
    <h1>Impression en cours</h1>
    <div class="prog"><div id="bar"></div></div>
    <p class="muted">Sortie papier côté droit, sous le capot arrière.</p>
    <p class="note">Ne vous éloignez pas, les feuilles sortent en quelques secondes.</p>
    <button class="link" id="report">Rien ne sort ?</button>
  </section>
  <section id="s4" hidden>
    <div class="ok">✓</div>
    <h1 class="center">Vos feuilles vous attendent</h1>
    <p class="muted center">Sortie papier, côté droit.</p>
    <button class="cta" data-go="0">Imprimer autre chose</button>
  </section>
  <section id="s5" hidden>
    <div class="err" id="errtitle">Incident</div>
    <p class="muted" id="errmsg"></p>
    <button class="cta" data-go="0">Recommencer</button>
  </section>
</main>
<script src="app.js"></script>
</body></html>
EOF

cat > portal/app.css <<'EOF'
:root{--bg:#fff;--fg:#111;--muted:#6b7280;--line:#e5e7eb;--card:#f9fafb;--acc:#111;--ok:#16a34a;--err:#dc2626;--r:12px}
@media(prefers-color-scheme:dark){:root{--bg:#0d0d0d;--fg:#f5f5f5;--muted:#9ca3af;--line:#272727;--card:#171717;--acc:#f5f5f5}}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.5 Inter,system-ui,-apple-system,sans-serif}
header{display:flex;justify-content:space-between;align-items:center;padding:14px 20px;border-bottom:1px solid var(--line);font-size:14px}
#lang{background:none;border:1px solid var(--line);color:var(--fg);border-radius:999px;padding:4px 10px;font-size:12px}
main{padding:20px;max-width:520px;margin:0 auto;min-height:calc(100vh - 53px);display:flex;flex-direction:column}
section{display:flex;flex-direction:column;flex:1}
h1{font-size:24px;font-weight:600;margin:0 0 8px;letter-spacing:-.02em}
.center{text-align:center}
.muted{color:var(--muted);font-size:14px;margin:0 0 20px}
.rule{background:var(--card);border-radius:var(--r);padding:12px;font-size:14px}
button{font:inherit;cursor:pointer}
.drop,.sec{border-radius:var(--r);padding:18px;font-size:16px;margin-bottom:10px}
.drop{border:1px dashed var(--line);background:none;color:var(--fg)}
.sec{border:0;background:var(--card);color:var(--fg)}
.cta{margin-top:auto;border:0;border-radius:var(--r);padding:16px;font-size:16px;font-weight:600;background:var(--acc);color:var(--bg)}
.back{background:none;border:0;color:var(--muted);padding:0 0 16px;text-align:left;font-size:14px}
.link{background:none;border:0;color:var(--muted);text-decoration:underline;padding:20px 0}
.note{font-size:12px;color:var(--muted);line-height:1.5;margin-top:auto;padding-top:24px}
.chip{display:flex;justify-content:space-between;background:var(--card);border-radius:var(--r);padding:14px;font-size:14px;margin-bottom:16px;word-break:break-all}
.row{display:flex;justify-content:space-between;padding:6px 0;font-size:14px}
.row.tot{border-top:1px solid var(--line);margin-top:8px;padding-top:12px;font-weight:600}
.prog{height:6px;background:var(--line);border-radius:3px;overflow:hidden;margin:16px 0}
.prog>div{height:100%;width:0;background:var(--acc);transition:width .4s}
.ok{width:52px;height:52px;border-radius:50%;background:var(--ok);color:#fff;display:grid;place-items:center;font-size:26px;margin:24px auto 16px}
.err{background:var(--err);color:#fff;border-radius:var(--r);padding:12px;font-size:14px;margin-bottom:16px}
EOF

cat > portal/app.js <<'EOF'
const API = location.origin;
const P = new URLSearchParams(location.search).get('p');
const $ = s => document.querySelector(s);
const state = { file: null, job: null, pages: 0 };

const T = {
  fr: ['Choisir un fichier','Prendre une photo','Payer','Fichier refusé','Trop de pages'],
  en: ['Choose a file','Take a photo','Pay','File rejected','Too many pages']
};
let lang = (navigator.language || 'fr').slice(0,2);
if (!T[lang]) lang = 'en';
const t = i => T[lang][i];
function applyLang(){
  $('#lang').textContent = lang.toUpperCase();
  $('#pick').textContent = t(0); $('#shoot').textContent = t(1); $('#pay').textContent = t(2);
}
$('#lang').onclick = () => { lang = lang === 'fr' ? 'en' : 'fr'; applyLang(); };

function go(n){ for (let i=0;i<6;i++) $('#s'+i).hidden = i!==n; window.scrollTo(0,0); }
document.querySelectorAll('[data-go]').forEach(b => b.onclick = () => go(Number(b.dataset.go)));
function fail(title,msg){ $('#errtitle').textContent = title; $('#errmsg').textContent = msg; go(5); }

async function load(){
  const r = await fetch(`${API}/api/property/${P}`);
  if (!r.ok) return fail('Logement inconnu','Le lien est incomplet ou expiré.');
  const p = await r.json();
  $('#prop').textContent = p.name;
  $('#max').textContent = p.max_pages;
  $('#tarif').textContent = `${(p.price_first_cents/100).toFixed(2)} € la 1re page, ${(p.price_next_cents/100).toFixed(2)} € ensuite. Minimum ${(p.min_cents/100).toFixed(2)} €.`;
  if (p.free_pages) { $('#offert').hidden = false; $('#offert').textContent = `${p.free_pages} pages offertes avec votre séjour`; }
  state.prop = p;
}

$('#pick').onclick = () => $('#file').click();
$('#shoot').onclick = () => $('#cam').click();
$('#file').onchange = e => { state.file = e.target.files[0]; if (state.file) next(); };
$('#cam').onchange = e => { state.file = e.target.files[0]; if (state.file) next(); };

async function next(){
  const buf = new Uint8Array(await state.file.arrayBuffer());
  if (state.file.size > 15*1024*1024) return fail('Fichier trop lourd','15 Mo maximum.');
  try {
    const { PDFDocument } = await import('https://esm.sh/pdf-lib@1.17.1');
    const doc = await PDFDocument.load(buf);
    state.pages = doc.getPageCount();
  } catch { return fail(t(3),'Ce PDF est protégé ou illisible.'); }
  if (state.pages > state.prop.max_pages) return fail(t(4), `${state.prop.max_pages} pages maximum.`);

  const b = Math.max(0, state.pages - state.prop.free_pages);
  let cents = 0;
  if (b > 0) cents = Math.max(state.prop.price_first_cents + (b-1)*state.prop.price_next_cents, state.prop.min_cents);
  state.cents = cents;

  $('#fname').textContent = state.file.name;
  $('#npages').textContent = `${state.pages} p.`;
  $('#p1').textContent = `${(state.prop.price_first_cents/100).toFixed(2)} €`;
  $('#p2').textContent = `${(Math.max(0,b-1)*state.prop.price_next_cents/100).toFixed(2)} €`;
  $('#ptot').textContent = cents === 0 ? 'Offert' : `${(cents/100).toFixed(2)} €`;
  $('#pay').textContent = cents === 0 ? t(2) : `${t(2)} ${(cents/100).toFixed(2)} €`;
  go(1);
}

$('#pay').onclick = async () => {
  $('#pay').disabled = true;
  const fd = new FormData();
  fd.append('file', state.file);
  fd.append('property_token', P);
  const r = await fetch(`${API}/api/jobs`, { method:'POST', body: fd });
  const j = await r.json();
  $('#pay').disabled = false;
  if (!r.ok) return fail(t(3), j.error || 'Erreur');
  state.job = j;
  if (j.free) { go(3); return poll(); }

  const stripe = Stripe(state.prop.pk);
  const { error } = await stripe.confirmPayment({
    clientSecret: j.client_secret,
    confirmParams: { return_url: location.href },
    redirect: 'if_required'
  });
  if (error) return fail('Paiement refusé', error.message);
  go(3); poll();
};

$('#report').onclick = async () => {
  await fetch(`${API}/api/jobs/${state.job.job_id}/report`, { method:'POST', headers:{'content-type':'application/json'}, body: JSON.stringify({ job_token: state.job.job_token }) });
  fail('Remboursement lancé','Aucune page facturée au-delà de la première.');
};

function poll(){
  const iv = setInterval(async () => {
    const r = await fetch(`${API}/api/jobs/${state.job.job_id}?t=${state.job.job_token}`);
    if (!r.ok) return;
    const j = await r.json();
    $('#bar').style.width = Math.min(100,(j.pages_printed/j.pages)*100) + '%';
    if (j.status === 'done') { clearInterval(iv); go(4); }
    if (j.status === 'failed') { clearInterval(iv); fail('Impression interrompue','Vous ne serez pas débité au-delà de la première page.'); }
    if (j.status === 'refunded') { clearInterval(iv); fail('Remboursé','Le remboursement est en cours.'); }
  }, 1500);
  setTimeout(() => clearInterval(iv), 300000);
}

applyLang(); load(); go(0);
EOF

cat > dongle/package.json <<'EOF'
{ "name": "printagent", "type": "module", "private": true }
EOF

cat > dongle/agent.js <<'EOF'
import fs from 'node:fs';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const run = promisify(execFile);
const API = process.env.API_URL;
const KEY = process.env.DONGLE_KEY;
const PRINTER = process.env.PRINTER || 'HL2400';
const TMP = process.env.TMPDIR_AGENT || '/var/lib/printagent';
fs.mkdirSync(TMP, { recursive: true });
const H = { 'x-dongle-key': KEY, 'content-type': 'application/json' };

async function finish(id, ok, error){
  await fetch(`${API}/api/dongle/jobs/${id}/finish`, { method:'POST', headers:H, body: JSON.stringify({ ok, error }) }).catch(()=>{});
}

async function tick(){
  let job = null;
  try {
    const r = await fetch(`${API}/api/dongle/next`, { headers: H });
    if (r.ok) job = (await r.json()).job;
  } catch { return; }
  if (!job) return;

  const file = `${TMP}/${job.id}.pdf`;
  try {
    const pdf = await fetch(job.url).then(r => r.arrayBuffer());
    fs.writeFileSync(file, Buffer.from(pdf));
  } catch { return finish(job.id, false, 'telechargement_echoue'); }

  try {
    await run('lp', ['-d', PRINTER, '-o','media=A4','-o','Duplex=DuplexNoTumble','-o','job-sheets=none', file]);
    const deadline = Date.now() + 120000;
    let printed = 0;
    while (Date.now() < deadline) {
      await new Promise(r => setTimeout(r, 1000));
      const done = await run('sh',['-c',`lpstat -W completed -o ${PRINTER} 2>/dev/null | grep -c ${job.id}`]).then(r=>r.stdout.trim()).catch(()=>'0');
      const pending = await run('sh',['-c',`lpstat -o ${PRINTER} 2>/dev/null | grep -c ${job.id}`]).then(r=>r.stdout.trim()).catch(()=>'0');
      printed = Math.max(printed, Math.min(job.pages, job.pages - Number(pending)));
      await fetch(`${API}/api/dongle/jobs/${job.id}/progress`, { method:'POST', headers:H, body: JSON.stringify({ pages_printed: printed }) }).catch(()=>{});
      if (Number(done) > 0 && Number(pending) === 0) break;
    }
    if (printed >= job.pages) await finish(job.id, true);
    else await finish(job.id, false, 'sortie_incomplete');
  } catch { await finish(job.id, false, 'lp_echec'); }
  fs.rmSync(file, { force: true });
}

setInterval(tick, 3000);
console.log('agent démarré');
EOF

cat > dongle/install-dongle.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "root requis"; exit 1; }
apt-get update
apt-get install -y cups cups-client cups-filters printer-driver-brlaser nodejs nftables unattended-upgrades
lpadmin -p HL2400 -E -v "usb://Brother/HL-L2400DWE" -m brlaser
lpadmin -d HL2400
lpoptions -d HL2400 -o media=A4 -o Duplex=DuplexNoTumble
install -d /opt/printagent /var/lib/printagent
cp agent.js /opt/printagent/
printf 'API_URL=%s\nDONGLE_KEY=%s\n' "$API_URL" "$DONGLE_KEY" > /etc/printagent.env
chmod 600 /etc/printagent.env
cp units/printagent.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now printagent
cp units/nightly-reboot.service units/nightly-reboot.timer /etc/systemd/system/
systemctl enable --now nightly-reboot.timer
echo "terminé — systemctl status printagent"
EOF

cat > dongle/harden.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
GUEST_IF="${1:?usage: harden.sh <interface-invitee>}"
cat > /etc/nftables.conf <<NFT
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    iif lo accept
    iifname "$GUEST_IF" tcp dport { 80, 443 } accept
    iifname "$GUEST_IF" tcp dport { 631, 9100, 5353 } drop
    tcp dport 22 accept
    udp dport 53 accept
    ip protocol icmp accept
  }
  chain forward { type filter hook forward priority 0; policy accept; }
  chain output { type filter hook output priority 0; policy accept; }
}
NFT
systemctl enable --now nftables && nft -f /etc/nftables.conf
sed -i 's/^Listen .*/Listen localhost:631/' /etc/cups/cupsd.conf
for l in 'Browsing Off' 'BrowseLocalProtocols none' 'PreserveJobFiles No'; do
  grep -qxF "$l" /etc/cups/cupsd.conf || echo "$l" >> /etc/cups/cupsd.conf
done
systemctl restart cups
echo "durci — nft list ruleset"
EOF

cat > dongle/units/printagent.service <<'EOF'
[Unit]
Description=Print agent
After=network-online.target cups.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/printagent.env
ExecStart=/usr/bin/node /opt/printagent/agent.js
Restart=always
RestartSec=5
RuntimeMaxSec=86400
User=root
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/printagent /var/spool/cups
EOF

cat > dongle/units/nightly-reboot.timer <<'EOF'
[Unit]
Description=Redémarrage nocturne
[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true
[Install]
WantedBy=timers.target
EOF

cat > dongle/units/nightly-reboot.service <<'EOF'
[Unit]
Description=Redémarrage nocturne
[Service]
Type=oneshot
ExecStart=/bin/systemctl reboot
EOF

cat > design/tokens.json <<'EOF'
{
  "grid": 8, "gutter": 16, "margin": 20, "radius": 12, "tap": 44,
  "type": { "xs": 12, "sm": 14, "md": 17, "lg": 22, "xl": 28 },
  "weight": { "regular": 400, "medium": 500 },
  "light": { "bg": "#FFFFFF", "fg": "#111111", "muted": "#6B7280", "line": "#E5E7EB", "card": "#F9FAFB", "accent": "#111111" },
  "dark":  { "bg": "#0D0D0D", "fg": "#F5F5F5", "muted": "#9CA3AF", "line": "#272727", "card": "#171717", "accent": "#F5F5F5" },
  "state": { "ok": "#16A34A", "err": "#DC2626", "warn": "#D97706" },
  "screens": ["code","scan","accueil","fichier","options","recapitulatif","paiement","impression","termine","incident","remboursement","aide","legal","demo","staff"]
}
EOF

chmod +x dongle/*.sh
echo "OK : $(find . -type f -not -path './.git/*' | wc -l) fichiers"
