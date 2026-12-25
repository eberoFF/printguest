import Database from 'better-sqlite3';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const dbFile = process.env.DB_PATH
  ? path.resolve(DIR, process.env.DB_PATH)
  : path.join(DIR, 'printguest.db');
fs.mkdirSync(path.dirname(dbFile), { recursive: true });

export const db = new Database(dbFile);
db.pragma('journal_mode = WAL');

db.exec(`
CREATE TABLE IF NOT EXISTS properties(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  token TEXT UNIQUE NOT NULL,
  code TEXT UNIQUE,
  price_first_cents INTEGER NOT NULL DEFAULT 100,
  price_next_cents INTEGER NOT NULL DEFAULT 50,
  min_cents INTEGER NOT NULL DEFAULT 100,
  free_pages INTEGER NOT NULL DEFAULT 0,
  max_pages INTEGER NOT NULL DEFAULT 30,
  active INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS jobs(
  id TEXT PRIMARY KEY,
  property_id INTEGER NOT NULL,
  status TEXT NOT NULL,
  pages INTEGER NOT NULL,
  amount_cents INTEGER NOT NULL,
  file_path TEXT,
  stripe_pi TEXT,
  job_token TEXT UNIQUE NOT NULL,
  pages_printed INTEGER NOT NULL DEFAULT 0,
  error TEXT,
  created_at INTEGER NOT NULL,
  paid_at INTEGER,
  claimed_at INTEGER,
  finished_at INTEGER
);
CREATE TABLE IF NOT EXISTS dongles(
  id TEXT PRIMARY KEY,
  property_id INTEGER NOT NULL,
  key TEXT UNIQUE NOT NULL,
  last_seen INTEGER,
  status TEXT
);
CREATE INDEX IF NOT EXISTS idx_jobs_status ON jobs(status);
`);

try { db.exec('ALTER TABLE properties ADD COLUMN code TEXT'); } catch {}

export const newToken = () => crypto.randomBytes(24).toString('hex');
export const now = () => Math.floor(Date.now() / 1000);
