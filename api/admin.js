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
