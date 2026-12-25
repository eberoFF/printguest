const API = location.origin;
const P = new URLSearchParams(location.search).get('p');
const $ = s => document.querySelector(s);
const state = { file: null, job: null, pages: 0 };

const T = {
  fr: ['Choisir un fichier','Choisir une photo','Payer','Fichier refusé','Trop de pages'],
  en: ['Choose a file','Choose a photo','Pay','File rejected','Too many pages']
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
  if (state.file.type.startsWith('image/')) {
    try { state.file = await imageToPdf(state.file); }
    catch { return fail('Photo illisible', 'Essayez un autre fichier.'); }
  }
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

let stripe, cardEl;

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

  go(2);
  if (!stripe) stripe = Stripe(state.prop.pk);
  if (!cardEl) {
    const el = stripe.elements();
    cardEl = el.create('card');
    cardEl.mount('#card');
    cardEl.on('change', e => {
      $('#paycard').disabled = !e.complete;
      $('#carderr').textContent = e.error ? e.error.message : '';
    });
    $('#paycard').disabled = true;
  }
  $('#paycard').textContent = `${t(2)} ${(j.amount_cents/100).toFixed(2).replace('.', ',')} €`;
};

$('#paycard').onclick = async () => {
  $('#paycard').disabled = true;
  const { error } = await stripe.confirmCardPayment(state.job.client_secret, { payment_method: { card: cardEl } });
  if (error) { $('#paycard').disabled = false; return fail('Paiement refusé', error.message || 'Carte refusée.'); }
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

$('#manifest').href = 'manifest.webmanifest?p=' + encodeURIComponent(P);
if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js');

let promptEvent = null;
window.addEventListener('beforeinstallprompt', e => { e.preventDefault(); promptEvent = e; $('#install').hidden = false; });
$('#install').onclick = async () => { if (!promptEvent) return; promptEvent.prompt(); await promptEvent.userChoice; $('#install').hidden = true; };
const iOS = /iPad|iPhone|iPod/.test(navigator.userAgent);
if (iOS && !navigator.standalone) $('#iosHint').hidden = false;

applyLang(); load(); go(0);

async function imageToPdf(file) {
  const { PDFDocument } = await import('https://esm.sh/pdf-lib@1.17.1');
  const img = await createImageBitmap(file);
  const c = document.createElement('canvas');
  const k = Math.min(1, 2000 / Math.max(img.width, img.height));
  c.width = Math.round(img.width * k); c.height = Math.round(img.height * k);
  c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
  const blob = await new Promise(r => c.toBlob(r, 'image/jpeg', 0.85));
  const doc = await PDFDocument.create();
  const jpg = await doc.embedJpg(new Uint8Array(await blob.arrayBuffer()));
  const page = doc.addPage([595.28, 841.89]);
  const m = 24;
  const s = Math.min((page.getWidth() - m * 2) / jpg.width, (page.getHeight() - m * 2) / jpg.height);
  page.drawImage(jpg, {
    x: (page.getWidth() - jpg.width * s) / 2,
    y: (page.getHeight() - jpg.height * s) / 2,
    width: jpg.width * s, height: jpg.height * s
  });
  return new File([await doc.save()], file.name.replace(/\.\w+$/, '') + '.pdf', { type: 'application/pdf' });
}
