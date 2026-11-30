/**
 * A tiny in-memory PostgREST behind a fake `fetch`, for counting what the app
 * asks the server for. Plug it into a real supabase-js client:
 *
 *   const pg = fakePostgrest({ sales: [...], clients: [...] });
 *   const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch } });
 *   ...
 *   pg.requests  // [{ method, table, params, url }]
 *
 * Understands only what the sales hooks use: eq / in / gt / is.null, `or` of
 * `in` lists, a one-column order (with Postgres' NULLS default), and the
 * offset/limit paging supabase-js sends for .range(). An embedded
 * `sale_items(...)` select returns each sale's `sale_items` array as stored.
 */
export function fakePostgrest(tables = {}, { rpc = {}, other = {}, latencyMs = 0 } = {}) {
  const db = {};
  for (const [t, rows] of Object.entries(tables)) db[t] = rows.map((r) => ({ ...r }));
  const requests = [];
  const holds = [];
  const opts = { ignoreTenantFilter: false };

  const unq = (v) => v.replace(/^"(.*)"$/, '$1').replace(/\\"/g, '"');
  const parseList = (v) => v.replace(/^\(|\)$/g, '').split(',').map((x) => unq(x.trim())).filter(Boolean);

  const test = (row, col, expr) => {
    const [op, ...restParts] = expr.split('.');
    const val = restParts.join('.');
    const cell = row[col];
    if (op === 'eq') return String(cell) === unq(val);
    if (op === 'in') return parseList(val).includes(String(cell));
    if (op === 'gt') {
      if (cell == null) return false;
      const a = Date.parse(cell); const b = Date.parse(unq(val));
      if (Number.isFinite(a) && Number.isFinite(b) && /\d{4}-\d{2}/.test(String(cell))) return a > b;
      return Number(cell) > Number(unq(val));
    }
    if (op === 'is' && val === 'null') return cell == null;
    if (op === 'not') return !test(row, col, val);
    if (op === 'neq') return String(cell) !== unq(val);
    const cmp = (a, b) => {
      const na = Number(a); const nb = Number(b);
      if (a !== '' && b !== '' && Number.isFinite(na) && Number.isFinite(nb)) return na - nb;
      return String(a) < String(b) ? -1 : String(a) > String(b) ? 1 : 0;
    };
    if (op === 'gte') return cell != null && cmp(cell, unq(val)) >= 0;
    if (op === 'lte') return cell != null && cmp(cell, unq(val)) <= 0;
    if (op === 'lt') return cell != null && cmp(cell, unq(val)) < 0;
    throw new Error(`fakePostgrest: unsupported filter ${col}=${expr}`);
  };

  const orMatch = (row, expr) => {
    // or=(id.in.("a","b"),sale_id.in.("c"))
    const inner = expr.replace(/^\(|\)$/g, '');
    const parts = inner.match(/[a-z_]+\.in\.\([^)]*\)/gi) || [];
    return parts.some((p) => {
      const [col, , ...rest] = p.split('.');
      return test(row, col, `in.${rest.join('.')}`);
    });
  };

  const fetchImpl = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' ? input : input.url);
    const method = (init.method || 'GET').toUpperCase();
    const m = url.pathname.match(/\/rest\/v1\/(.+)$/);
    const table = m ? m[1] : url.pathname;
    const params = Object.fromEntries(url.searchParams.entries());
    // Every filter, including a column filtered twice (date=gte & date=lte).
    const entries = [...url.searchParams.entries()];
    const req = { method, table, params, entries, url: url.toString(), bytes: 0 };
    requests.push(req);
    const json = (v, status = 200) => new Response(JSON.stringify(v ?? null), { status, headers: { 'content-type': 'application/json' } });
    if (m && table.startsWith('rpc/')) {
      const fn = table.slice(4);
      let body = {};
      try { body = init.body ? JSON.parse(init.body) : {}; } catch (_) { body = {}; }
      req.body = body;
      return json(rpc[fn] ? rpc[fn](body, db) : null);
    }
    if (!m) {
      const h = Object.entries(other).find(([path]) => url.pathname.startsWith(path));
      return h ? json(h[1](init, db)) : json({ error: 'not found' }, 404);
    }
    // Snapshot the answer NOW (as the server would), then optionally hold it
    // back, so a test can make two answers arrive out of order.
    let rows = (db[table] || []).filter((row) => entries.every(([k, v]) => {
      if (['select', 'order', 'offset', 'limit'].includes(k)) return true;
      if (k === 'tenant_id' && opts.ignoreTenantFilter) return true;
      if (k === 'or') return orMatch(row, v);
      return test(row, k, v);
    }));
    if (params.order) {
      // order=col.desc.nullslast -- one column, as the hooks use it.
      const [col, dir = 'asc', nulls] = params.order.split(',')[0].split('.');
      const desc = dir === 'desc';
      const nullsFirst = nulls ? nulls === 'nullsfirst' : desc;   // Postgres' default
      rows = rows.slice().sort((a, b) => {
        const x = a[col]; const y = b[col];
        if (x == null && y == null) return 0;
        if (x == null) return nullsFirst ? -1 : 1;
        if (y == null) return nullsFirst ? 1 : -1;
        const c = String(x) < String(y) ? -1 : String(x) > String(y) ? 1 : 0;
        return desc ? -c : c;
      });
    }
    const offset = Number(params.offset || 0);
    const limit = params.limit != null ? Number(params.limit) : rows.length;
    const total = rows.length;
    rows = rows.slice(offset, offset + limit);
    const body = JSON.stringify(rows);
    req.bytes = body.length;
    // A real request takes time; two screens asking together overlap.
    if (latencyMs) await new Promise((r) => setTimeout(r, latencyMs));
    const hold = holds.find((h) => h.match(req));
    if (hold) { holds.splice(holds.indexOf(hold), 1); await hold.promise; }
    return new Response(body, {
      status: 200,
      headers: {
        'content-type': 'application/json',
        'content-range': `${offset}-${offset + rows.length - 1}/${total}`,
      },
    });
  };

  return {
    fetch: fetchImpl,
    requests,
    db,
    reset() { requests.length = 0; },
    opts,
    /** Hold back the answer to the next request matching `match`; returns release(). */
    hold(match) {
      let release;
      const promise = new Promise((r) => { release = r; });
      holds.push({ match, promise });
      return () => release();
    },
    upsert(table, row) {
      db[table] ||= [];
      const i = db[table].findIndex((r) => r.id === row.id);
      if (i >= 0) db[table][i] = { ...db[table][i], ...row };
      else db[table].push({ ...row });
    },
    remove(table, id) { db[table] = (db[table] || []).filter((r) => r.id !== id); },
  };
}
