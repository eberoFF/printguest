export function priceFor(p, pages) {
  if (pages > p.max_pages) return { ok: false, reason: 'trop_de_pages' };
  const billable = Math.max(0, pages - p.free_pages);
  if (billable === 0) return { ok: true, cents: 0 };
  let cents = p.price_first_cents + (billable - 1) * p.price_next_cents;
  cents = Math.max(cents, p.min_cents);
  return { ok: true, cents };
}
