import zlib from 'node:zlib';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const OUT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../portal');

function png(w, h, draw) {
  const px = Buffer.alloc(w * h * 4);
  const set = (x, y, r, g, b) => {
    if (x < 0 || y < 0 || x >= w || y >= h) return;
    const i = (y * w + x) * 4;
    px[i] = r; px[i+1] = g; px[i+2] = b; px[i+3] = 255;
  };
  draw(set, w, h);
  const raw = Buffer.alloc((w * 4 + 1) * h);
  for (let y = 0; y < h; y++) px.copy(raw, y * (w * 4 + 1) + 1, y * w * 4, (y + 1) * w * 4);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 6;
  const ch = (t, d) => {
    const l = Buffer.alloc(4); l.writeUInt32BE(d.length);
    const td = Buffer.concat([Buffer.from(t), d]);
    const c = Buffer.alloc(4); c.writeUInt32BE(zlib.crc32(td) >>> 0);
    return Buffer.concat([l, td, c]);
  };
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    ch('IHDR', ihdr), ch('IDAT', zlib.deflateSync(raw)), ch('IEND', Buffer.alloc(0))
  ]);
}

function draw(set, w, h, mode) {
  const r = mode === 'maskable' || mode === 'fg' ? 0 : Math.round(w * 0.22);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const cx = Math.min(x, w - 1 - x), cy = Math.min(y, h - 1 - y);
    if (r && cx < r && cy < r && Math.hypot(r - cx, r - cy) > r) continue;
    if (mode === 'bg') set(x, y, 17, 17, 17);
    else if (mode === 'fg') set(x, y, 0, 0, 0), pxAlpha(set, x, y);
    else set(x, y, 17, 17, 17);
  }
  const k = mode === 'maskable' ? 0.62 : mode === 'fg' ? 0.52 : 1;
  const cx0 = w / 2, cy0 = h / 2;
  const box = (x0, y0, x1, y1, col) => {
    const ax = cx0 + (x0 - 0.5) * w * k, bx = cx0 + (x1 - 0.5) * w * k;
    const ay = cy0 + (y0 - 0.5) * h * k, by = cy0 + (y1 - 0.5) * h * k;
    for (let y = Math.round(ay); y < Math.round(by); y++)
      for (let x = Math.round(ax); x < Math.round(bx); x++) set(x, y, ...col);
  };
  const W = [255, 255, 255], D = mode === 'fg' ? [0, 0, 0] : [17, 17, 17];
  box(0.33, 0.17, 0.67, 0.33, W);
  box(0.22, 0.33, 0.78, 0.64, W);
  box(0.30, 0.43, 0.70, 0.47, D);
  box(0.35, 0.64, 0.65, 0.81, W);
}
function pxAlpha() {}

const jobs = [
  ['icon-192.png', 192, 'normal'],
  ['icon-512.png', 512, 'normal'],
  ['icon-512-maskable.png', 512, 'maskable'],
  ['icon-1024.png', 1024, 'normal'],
  ['apple-touch-icon.png', 180, 'normal'],
  ['android-fg.png', 432, 'fg'],
  ['android-bg.png', 432, 'bg']
];
for (const [name, size, mode] of jobs)
  fs.writeFileSync(path.join(OUT, name), png(size, size, (s, w, h) => draw(s, w, h, mode)));
console.log('icônes : ' + jobs.length);
