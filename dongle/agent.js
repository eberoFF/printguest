import fs from 'node:fs';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const run = promisify(execFile);
const API = (process.env.API_URL || '').replace(/\/$/, '');
const KEY = process.env.DONGLE_KEY;
const PRINTER = process.env.PRINTER || 'HL2400';
const TMP = process.env.TMPDIR_AGENT || '/var/lib/printagent';
const C_ENV = { ...process.env, LC_ALL: 'C' };

fs.mkdirSync(TMP, { recursive: true });
const H = { 'x-dongle-key': KEY, 'content-type': 'application/json' };
let busy = false;

async function toner() {
  try {
    const { stdout } = await run('sh', ['-c',
      `printf '\\033%-12345X@PJL INFO STATUS\\r\\n\\033%-12345X' > /dev/usb/lp0; timeout 2 cat /dev/usb/lp0`
    ]);
    const m = stdout.match(/CODE=(\w+)/);
    return m ? m[1] : 'unknown';
  } catch {
    return 'unknown';
  }
}

async function lpstatJobs(mode) {
  try {
    const { stdout } = await run('lpstat', ['-W', mode, '-o', PRINTER], { env: C_ENV });
    return stdout.split('\n').map(l => l.trim().split(/\s+/)[0]).filter(Boolean);
  } catch {
    return [];
  }
}

async function heartbeat() {
  try {
    const queued = (await lpstatJobs('not-completed')).length;
    await fetch(`${API}/api/dongle/status`, {
      method: 'POST',
      headers: H,
      body: JSON.stringify({ toner: await toner(), queued, at: Date.now() })
    });
  } catch (e) {
    console.error('heartbeat:', e.message);
  }
}

async function finish(id, ok, error) {
  await fetch(`${API}/api/dongle/jobs/${id}/finish`, {
    method: 'POST',
    headers: H,
    body: JSON.stringify({ ok, error })
  }).catch(() => {});
}

async function tick() {
  if (busy) return;
  busy = true;
  let file = null;
  try {
    let job = null;
    try {
      const r = await fetch(`${API}/api/dongle/next`, { headers: H });
      if (r.ok) job = (await r.json()).job;
    } catch {
      return;
    }
    if (!job) return;

    console.log('job reçu:', job.id, job.pages, 'pages');
    file = `${TMP}/${job.id}.pdf`;

    try {
      const r = await fetch(job.path ? `${API}${job.path}` : job.url, { headers: { 'x-dongle-key': KEY } });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      fs.writeFileSync(file, Buffer.from(await r.arrayBuffer()));
    } catch (e) {
      console.error('download:', e.message);
      return await finish(job.id, false, 'telechargement_echoue');
    }

    try {
      const { stdout: lpOut } = await run('lp', [
        '-d', PRINTER, '-o', 'media=A4', '-o', 'Duplex=DuplexNoTumble', '-o', 'job-sheets=none', file
      ], { env: C_ENV });

      const cupsId = (lpOut.match(/request id is (\S+)/) || [])[1];
      if (!cupsId) throw new Error('cups_id_introuvable: ' + lpOut.trim());

      const deadline = Date.now() + 120_000;
      let completed = false;
      while (Date.now() < deadline) {
        await new Promise(r => setTimeout(r, 1000));
        const doneList = await lpstatJobs('completed');
        const pendingList = await lpstatJobs('not-completed');
        if (doneList.includes(cupsId) && !pendingList.includes(cupsId)) {
          completed = true;
          break;
        }
      }

      if (completed) {
        await fetch(`${API}/api/dongle/jobs/${job.id}/progress`, {
          method: 'POST',
          headers: H,
          body: JSON.stringify({ pages_printed: job.pages })
        }).catch(() => {});
        await finish(job.id, true);
      } else {
        await finish(job.id, false, 'sortie_incomplete');
      }
    } catch (e) {
      console.error('lp:', e.message);
      await finish(job.id, false, 'lp_echec');
    }
  } finally {
    if (file) fs.rmSync(file, { force: true });
    busy = false;
  }
}

setInterval(heartbeat, 30_000);
setInterval(tick, 3_000);
console.log('agent démarré');
