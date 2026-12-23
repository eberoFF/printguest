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
