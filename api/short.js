const A = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
export const newCode = (n = 4) => Array.from(crypto.getRandomValues(new Uint8Array(n)))
  .map(b => A[b % A.length]).join('');

export function shortRoutes(app, db) {
  const hits = new Map();
  const limited = ip => {
    const t = Date.now(), w = hits.get(ip) || [];
    const keep = w.filter(x => t - x < 60000);
    keep.push(t); hits.set(ip, keep);
    return keep.length <= 20;
  };

  app.get('/p/:token', (req, res) => {
    const p = db.prepare('SELECT token FROM properties WHERE token=? AND active=1').get(req.params.token);
    if (!p) return res.redirect(302, '/');
    res.redirect(302, `/portal/?p=${p.token}`);
  });

  app.get('/', (req, res) => res.sendFile(new URL('../portal/code.html', import.meta.url).pathname));

  app.get('/api/code/:code', (req, res) => {
    if (!limited(req.ip)) return res.status(429).json({ error: 'trop_de_tentatives' });
    const p = db.prepare('SELECT token FROM properties WHERE code=? AND active=1')
      .get(String(req.params.code).toUpperCase());
    if (!p) return res.status(404).json({ error: 'code_inconnu' });
    res.json({ token: p.token });
  });
}
