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
