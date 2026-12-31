/**
 * A tiny in-memory PostgREST behind a fake `fetch`, for counting what the app
 * asks the server for. Plug it into a real supabase-js client:
 *
 *   const pg = fakePostgrest({ sales: [...], clients: [...] });
 *   const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch } });
 *   ...
 *   pg.requests  // [{ method, table, params, url }]
 *
 * Understands only what the sales hooks use: eq / in / gt / is.null, like,
 * `or` of `in` lists and of `and(...)` groups, an order (with Postgres' NULLS default), and the
 * offset/limit paging supabase-js sends for .range(). An embedded
 * `sale_items(...)` select returns each sale's `sale_items` array as stored.
 */
export function fakePostgrest(tables = {}, { rpc = {}, other = {}, latencyMs = 0 } = {}) {
  const db = {};
  for (const [t, rows] of Object.entries(tables)) db[t] = rows.map((r) => ({ ...r }));
  const requests = [];
  const holds = [];
  // maxRows: the server's own cap on one answer (1,000 on the real one).
  const opts = { ignoreTenantFilter: false, maxRows: Infinity, failRead: null };

  const unq = (v) => v.replace(/^"(.*)"$/, '$1').replace(/\\"/g, '"');
  // Each filter text is taken apart once, not once per row: 1,500 rows against
  // a list of 250 ids is 375,000 pieces, and on a loaded machine that alone
  // passed the 5 s test limit.
  const once = (parse) => {
    const seen = new Map();
    return (v) => { if (!seen.has(v)) seen.set(v, parse(v)); return seen.get(v); };
  };
  const parseList = once((v) => new Set(v.replace(/^\(|\)$/g, '').split(',').map((x) => unq(x.trim())).filter(Boolean)));

  const test = (row, col, expr) => {
    const [op, ...restParts] = expr.split('.');
    const val = restParts.join('.');
    const cell = row[col];
    if (op === 'eq') return String(cell) === unq(val);
    if (op === 'in') return parseList(val).has(String(cell));
    if (op === 'gt') {
      if (cell == null) return false;
      const a = Date.parse(cell); const b = Date.parse(unq(val));
      if (Number.isFinite(a) && Number.isFinite(b) && /\d{4}-\d{2}/.test(String(cell))) return a > b;
      return Number(cell) > Number(unq(val));
    }
    if (op === 'is' && val === 'null') return cell == null;
    if (op === 'not') return cell != null && !test(row, col, val);   // SQL: NOT on NULL is not true
    if (op === 'neq') return String(cell) !== unq(val);
    const cmp = (a, b) => {
      const na = Number(a); const nb = Number(b);
      if (a !== '' && b !== '' && Number.isFinite(na) && Number.isFinite(nb)) return na - nb;
      return String(a) < String(b) ? -1 : String(a) > String(b) ? 1 : 0;
    };
    if (op === 'gte') return cell != null && cmp(cell, unq(val)) >= 0;
    if (op === 'lte') return cell != null && cmp(cell, unq(val)) <= 0;
    if (op === 'lt') return cell != null && cmp(cell, unq(val)) < 0;
    if (op === 'like') {
      if (cell == null) return false;
      const re = new RegExp(`^${unq(val).replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/[*%]/g, '.*').replace(/_/g, '.')}$`, 's');
      return re.test(String(cell));
    }
    throw new Error(`fakePostgrest: unsupported filter ${col}=${expr}`);
  };

  // Split "a,b(c,d),e" at top-level commas only.
  const splitTop = once((inner) => {
    const out = []; let depth = 0; let cur = '';
    for (const ch of inner) {
      if (ch === '(') depth += 1;
      if (ch === ')') depth -= 1;
      if (ch === ',' && depth === 0) { out.push(cur); cur = ''; } else cur += ch;
    }
    if (cur) out.push(cur);
    return out;
  });
  // One item of an or/and list: and(...), or(...), or col.op.value.
  const itemMatch = (row, item) => {
    const nested = item.match(/^(and|or)\((.*)\)$/s);
    if (nested) {
      const parts = splitTop(nested[2]);
      return nested[1] === 'and' ? parts.every((p) => itemMatch(row, p)) : parts.some((p) => itemMatch(row, p));
    }
    const dot = item.indexOf('.');
    return test(row, item.slice(0, dot), item.slice(dot + 1));
  };
  const orMatch = (row, expr) => {
    // or=(id.in.("a","b"),sale_id.in.("c")), or=(and(date.gte.x,date.lt.y),date.not.like.____-__-__*)
    const inner = expr.replace(/^\(|\)$/g, '');
    return splitTop(inner).some((p) => itemMatch(row, p));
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
      // order=col.desc.nullslast,col2.asc -- each column in turn.
      const by = params.order.split(',').map((part) => {
        const [col, dir = 'asc', nulls] = part.split('.');
        const desc = dir === 'desc';
        return { col, desc, nullsFirst: nulls ? nulls === 'nullsfirst' : desc };   // Postgres' default
      });
      rows = rows.slice().sort((a, b) => {
        for (const { col, desc, nullsFirst } of by) {
          const x = a[col]; const y = b[col];
          if (x == null && y == null) continue;
          if (x == null) return nullsFirst ? -1 : 1;
          if (y == null) return nullsFirst ? 1 : -1;
          const c = String(x) < String(y) ? -1 : String(x) > String(y) ? 1 : 0;
          if (c) return desc ? -c : c;
        }
        return 0;
      });
    }
    const offset = Number(params.offset || 0);
    if (opts.failRead?.(req)) return json({ message: 'read failed' }, 500);
    const limit = Math.min(params.limit != null ? Number(params.limit) : rows.length, opts.maxRows);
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
