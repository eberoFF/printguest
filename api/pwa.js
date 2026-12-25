export function pwaRoutes(app) {
  app.use((req, res, next) => {
    res.setHeader('Referrer-Policy', 'same-origin');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Permissions-Policy', 'geolocation=(), microphone=()');
    res.setHeader('Content-Security-Policy', [
      "default-src 'self'",
      "script-src 'self' 'unsafe-inline' https://js.stripe.com https://esm.sh",
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' data: blob:",
      "connect-src 'self' https://api.stripe.com https://esm.sh",
      "frame-src https://js.stripe.com https://hooks.stripe.com",
      "object-src 'none'", "base-uri 'self'"
    ].join('; '));
    next();
  });

  app.get('/portal/manifest.webmanifest', (req, res) => {
    const p = String(req.query.p || '');
    res.type('application/manifest+json');
    res.send(JSON.stringify({
      id: `/portal/?p=${encodeURIComponent(p)}`,
      name: 'Impression', short_name: 'Impression',
      description: "Impression payante à la page pour les voyageurs",
      lang: 'fr', dir: 'ltr', categories: ['productivity', 'utilities'],
      start_url: `/portal/?p=${encodeURIComponent(p)}`,
      scope: '/portal/', display: 'standalone', orientation: 'portrait',
      background_color: '#ffffff', theme_color: '#111111',
      prefer_related_applications: false,
      icons: [
        { src: 'icon-192.png', sizes: '192x192', type: 'image/png' },
        { src: 'icon-512.png', sizes: '512x512', type: 'image/png' },
        { src: 'icon-512-maskable.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' }
      ]
    }));
  });

  app.get('/.well-known/apple-app-site-association', (req, res) => {
    res.type('application/json');
    res.send(JSON.stringify({
      applinks: { details: [{
        appID: `${process.env.APPLE_TEAM_ID || 'TEAMID'}.${process.env.APPLE_BUNDLE_ID || 'ai.printguest.app'}`,
        paths: ['/portal/*']
      }] }
    }));
  });

  app.get('/.well-known/assetlinks.json', (req, res) => {
    res.type('application/json');
    res.send(JSON.stringify([{
      relation: ['delegate_permission/common.handle_all_urls'],
      target: {
        namespace: 'android_app',
        package_name: process.env.ANDROID_PACKAGE || 'ai.printguest.app',
        sha256_cert_fingerprints: [process.env.ANDROID_SHA256 || '']
      }
    }]));
  });

  app.get('/robots.txt', (req, res) => res.type('text/plain').send('User-agent: *\nDisallow: /api/\nDisallow: /files/\n'));
}
