import 'dotenv/config';
import express from 'express';
import multer from 'multer';
import Stripe from 'stripe';
import { PDFDocument } from 'pdf-lib';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { db, newToken, now } from './db.js';
import { priceFor } from './pricing.js';
import { pwaRoutes } from './pwa.js';
import { shortRoutes } from './short.js';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const FILES = path.join(DIR, 'files');
fs.mkdirSync(FILES, { recursive: true });

const stripe = new Stripe(process.env.STRIPE_SECRET);
const app = express();
app.set('trust proxy', 1);

const wrap = fn => (req, res, next) => Promise.resolve(fn(req, res, next)).catch(next);
const up = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: (Number(process.env.MAX_UPLOAD_MB) || 15) * 1024 * 1024 }
});

app.post('/webhook', express.raw({ type: 'application/json' }), (req, res) => {
  let ev;
  try {
    ev = stripe.webhooks.constructEvent(req.body, req.headers['stripe-signature'], process.env.STRIPE_WEBHOOK_SECRET);
  } catch (e) {
    return res.status(400).send(`bad signature: ${e.message}`);
  }
  if (ev.type === 'payment_intent.succeeded') {
    db.prepare(`UPDATE jobs SET status='paid', paid_at=? WHERE id=? AND status='awaiting_payment'`)
      .run(now(), ev.data.object.metadata.job_id);
  }
  res.json({ received: true });
});

pwaRoutes(app);
app.use('/portal', express.static(path.join(DIR, '../portal')));
app.use(express.json());
shortRoutes(app, db);

app.get('/api/property/:token', (req, res) => {
  const p = db.prepare(
    'SELECT name,price_first_cents,price_next_cents,min_cents,free_pages,max_pages FROM properties WHERE token=? AND active=1'
  ).get(req.params.token);
  if (!p) return res.status(404).json({ error: 'inconnu' });
  res.json({ ...p, pk: process.env.STRIPE_PK });
});

app.post('/api/jobs', up.single('file'), wrap(async (req, res) => {
  const prop = db.prepare('SELECT * FROM properties WHERE token=? AND active=1').get(req.body.property_token || '');
  if (!prop) return res.status(404).json({ error: 'logement_inconnu' });
  if (!req.file) return res.status(400).json({ error: 'fichier_manquant' });

  let pages;
  try {
    const doc = await PDFDocument.load(req.file.buffer, { ignoreEncryption: false });
    pages = doc.getPageCount();
    if (pages < 1) throw new Error('vide');
  } catch {
    return res.status(422).json({ error: 'pdf_invalide_ou_protege' });
  }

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

  let pi;
  try {
    pi = await stripe.paymentIntents.create({
      amount: price.cents,
      currency: process.env.CURRENCY || 'eur',
      payment_method_types: ['card'],
      metadata: { job_id: id }
    });
  } catch (e) {
    console.error('stripe', e.message);
    db.prepare(`UPDATE jobs SET status='erreur_paiement' WHERE id=?`).run(id);
    return res.status(503).json({ error: 'paiement_indisponible' });
  }

  db.prepare('UPDATE jobs SET stripe_pi=? WHERE id=?').run(pi.id, id);
  res.json({ job_id: id, job_token: jobToken, pages, amount_cents: price.cents, client_secret: pi.client_secret });
}));

app.get('/api/jobs/:id', (req, res) => {
  const j = db.prepare('SELECT id,status,pages,pages_printed,amount_cents FROM jobs WHERE id=? AND job_token=?')
    .get(req.params.id, req.query.t || '');
  if (!j) return res.status(404).json({ error: 'inconnu' });
  res.json(j);
});

app.post('/api/jobs/:id/report', wrap(async (req, res) => {
  const j = db.prepare('SELECT * FROM jobs WHERE id=? AND job_token=?').get(req.params.id, req.body.job_token || '');
  if (!j) return res.status(404).json({ error: 'inconnu' });
  await refund(j, 'signale_par_voyageur');
  res.json({ ok: true });
}));

function dongleAuth(req, res, next) {
  const d = db.prepare('SELECT * FROM dongles WHERE key=?').get(req.header('x-dongle-key') || '');
  if (!d) return res.status(401).json({ error: 'dongle_inconnu' });
  req.dongle = d;
  db.prepare('UPDATE dongles SET last_seen=? WHERE id=?').run(now(), d.id);
  next();
}

app.get('/api/dongle/next', dongleAuth, (req, res) => {
  const j = db.prepare(`SELECT * FROM jobs WHERE property_id=? AND status='paid' ORDER BY paid_at LIMIT 1`)
    .get(req.dongle.property_id);
  if (!j) return res.json({ job: null });
  db.prepare(`UPDATE jobs SET status='printing', claimed_at=? WHERE id=?`).run(now(), j.id);
  res.json({
    job: { id: j.id, path: `/files/${j.id}.pdf`, url: `${process.env.BASE_URL}/files/${j.id}.pdf`, pages: j.pages }
  });
});

app.post('/api/dongle/jobs/:id/progress', dongleAuth, (req, res) => {
  db.prepare(`UPDATE jobs SET pages_printed=? WHERE id=? AND property_id=?`)
    .run(Number(req.body.pages_printed) || 0, req.params.id, req.dongle.property_id);
  res.json({ ok: true });
});

app.post('/api/dongle/jobs/:id/finish', dongleAuth, wrap(async (req, res) => {
  const j = db.prepare('SELECT * FROM jobs WHERE id=? AND property_id=?')
    .get(req.params.id, req.dongle.property_id);
  if (!j) return res.status(404).json({ error: 'inconnu' });
  if (req.body.ok) {
    db.prepare(`UPDATE jobs SET status='done', finished_at=?, pages_printed=? WHERE id=?`).run(now(), j.pages, j.id);
  } else {
    db.prepare(`UPDATE jobs SET status='failed', error=?, finished_at=? WHERE id=?`)
      .run(String(req.body.error || ''), now(), j.id);
    await refund(j, req.body.error || 'echec_impression');
  }
  res.json({ ok: true });
}));

app.post('/api/dongle/status', dongleAuth, (req, res) => {
  db.prepare('UPDATE dongles SET status=? WHERE id=?').run(JSON.stringify(req.body || {}), req.dongle.id);
  res.json({ ok: true, server_time: now() });
});

app.get('/files/:id.pdf', dongleAuth, (req, res) => {
  const j = db.prepare(`SELECT file_path FROM jobs WHERE id=? AND property_id=? AND status IN ('paid','printing')`)
    .get(req.params.id, req.dongle.property_id);
  if (!j || !j.file_path || !fs.existsSync(j.file_path)) return res.status(404).end();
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
  for (const j of db.prepare(`SELECT * FROM jobs WHERE status='printing' AND claimed_at < ?`).all(autoLimit)) {
    refund(j, 'aucune_sortie_papier');
  }
  const purge = now() - 2 * 3600;
  for (const j of db.prepare(`SELECT * FROM jobs WHERE finished_at < ? AND file_path IS NOT NULL`).all(purge)) {
    fs.rmSync(j.file_path, { force: true });
    db.prepare('UPDATE jobs SET file_path=NULL WHERE id=?').run(j.id);
  }
}, 60_000);

app.use((err, req, res, next) => {
  console.error(err);
  res.status(500).json({ error: 'erreur_interne' });
});

process.on('unhandledRejection', e => console.error('unhandled', e));
app.listen(process.env.PORT || 8080, () => console.log('api prête sur', process.env.PORT || 8080));
