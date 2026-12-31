// account-deletion (edge function): the page's answers and the mails, against a
// pretend database and a pretend Resend. Nothing reaches the network.
import { describe, it, expect } from 'vitest';
import { handle, newCode, sendWaiting, takeBackToken } from '../../supabase/functions/account-deletion/handler.ts';
import { dayText, mailText } from '../../supabase/functions/account-deletion/mails.ts';

const PEPPER = 'p'.repeat(32);
const TICKET = '00000000-0000-4000-8000-000000000001';
const REQ = '00000000-0000-4000-8000-000000000002';
const ENV = { RESEND_API_KEY: 'test-key', DELETION_CODE_PEPPER: PEPPER, DELETION_ALERT_EMAIL: 'us@example.test' };

function world({ env = ENV, rpc = {}, resend = () => new Response('{"id":"m1"}') } = {}) {
  const w = { calls: [], mails: [], logs: [], later: [] };
  w.deps = {
    env: (k) => env[k],
    rpc: async (fn, args) => {
      w.calls.push({ fn, args });
      const a = typeof rpc[fn] === 'function' ? rpc[fn](args) : rpc[fn];
      return a?.error ? { data: null, error: a.error } : { data: a ?? null, error: null };
    },
    fetch: async (url, init) => { w.mails.push({ url, key: init.headers['Idempotency-Key'], ...JSON.parse(init.body) }); return resend(w.mails.length); },
    background: (p) => { w.later.push(p); },
    log: (event, fields) => { w.logs.push(JSON.stringify({ event, ...fields })); },
  };
  w.post = async (body, headers = {}) => {
    const res = await handle(new Request('https://x.test/', { method: 'POST', headers, body: typeof body === 'string' ? body : JSON.stringify(body) }), w.deps);
    return { code: res.status, body: await res.json() };
  };
  w.settle = () => Promise.all(w.later);
  return w;
}
const start = (send) => ({ deletion_code_start: { status: 'ok', ticket: TICKET, send } });
const mail = (over) => ({ mail_id: 7, kind: 'ASKED', request_id: REQ, request_kind: 'SHOP', due_on: '2027-01-29', ours: false,
  to: 'one@example.test', mine: true, shop_name: 'Corner Shop', asked_by_name: 'Owner One', can_take_back: true, ...over });

describe('asking for a code', () => {
  it('a known and an unknown email get the same answer, before any mail is sent', async () => {
    const known = world({ rpc: start(true), resend: () => new Promise(() => {}) }); // Resend never answers
    const unknown = world({ rpc: start(false) });
    const a = await known.post({ action: 'start', email: ' One@Example.test ' });
    const b = await unknown.post({ action: 'start', email: 'nobody@example.test' });
    expect(a).toEqual(b);
    expect(a).toEqual({ code: 200, body: { status: 'ok', ticket: TICKET } });
    expect(known.mails.map((m) => m.to)).toEqual([['one@example.test']]);
    expect(unknown.mails).toEqual([]);
  });
  it('the database gets hashes, and the mailed code is the one that was hashed', async () => {
    const w = world({ rpc: { ...start(true), deletion_code_confirm: { status: 'wrong' } } });
    await w.post({ action: 'start', email: 'one@example.test' }, { 'cf-connecting-ip': '192.0.2.1' });
    await w.settle();
    const sent = w.calls[0].args;
    for (const k of ['p_email_hash', 'p_ip_hash', 'p_code_hash']) expect(sent[k]).toMatch(/^[0-9a-f]{64}$/);
    const code = w.mails[0].text.match(/\d{6}/)[0];
    expect(JSON.stringify(sent)).not.toContain(code);
    expect(JSON.stringify(sent)).not.toContain('192.0.2.1');
    await w.post({ action: 'confirm', ticket: TICKET, email: 'ONE@example.test', code: `${code.slice(0, 3)} ${code.slice(3)}`, kind: 'LOGIN' });
    expect(w.calls[1].args.p_code_hash).toBe(sent.p_code_hash);
    expect(w.calls[1].args.p_email_hash).toBe(sent.p_email_hash);
  });
  it('a caller cannot make up the connection', async () => {
    const w = world({ rpc: start(false) });
    await w.post({ action: 'start', email: 'a@example.test' }, { 'x-forwarded-for': '198.51.100.1, 192.0.2.1' });
    await w.post({ action: 'start', email: 'a@example.test' }, { 'x-forwarded-for': '198.51.100.2, 192.0.2.1' });
    expect(w.calls[0].args.p_ip_hash).toBe(w.calls[1].args.p_ip_hash);
  });
  it('a limit is said, a bad email is refused before the database', async () => {
    const w = world({ rpc: { deletion_code_start: { status: 'minute' } } });
    expect(await w.post({ action: 'start', email: 'a@example.test' })).toEqual({ code: 429, body: { status: 'limit', limit: 'minute' } });
    for (const email of ['', 'a', 'a@b', 'a@example.test, b@example.test', '<a@example.test>', null, 5]) {
      expect((await w.post({ action: 'start', email })).body.status).toBe('bad_email');
    }
    expect(w.calls.length).toBe(1);
  });
  it('a mail that fails is logged without the address, and the page is told nothing', async () => {
    const w = world({ rpc: start(true), resend: () => new Response('bad "one@example.test"', { status: 422 }) });
    expect((await w.post({ action: 'start', email: 'one@example.test' })).code).toBe(200);
    await w.settle();
    expect(w.logs.join()).toContain('code_mail_failed');
    expect(w.logs.join()).not.toContain('one@example.test');
  });
  it.each([['no mail key', { ...ENV, RESEND_API_KEY: undefined }], ['a short pepper', { ...ENV, DELETION_CODE_PEPPER: 'short' }]])('%s: unavailable for everyone', async (_, env) => {
    const w = world({ env, rpc: start(true) });
    expect((await w.post({ action: 'start', email: 'one@example.test' })).code).toBe(503);
    expect(w.calls).toEqual([]);
  });
  it('codes are six digits', () => { for (let i = 0; i < 500; i++) expect(newCode()).toMatch(/^\d{6}$/); });
});

describe('confirming', () => {
  const ask = { action: 'confirm', ticket: TICKET, email: 'one@example.test', code: '123456', kind: 'SHOP', shop_name: 'Corner Shop' };
  it('the database\'s answer is passed on; the mails go only when a request stands', async () => {
    const good = { status: 'ok', kind: 'SHOP', due_on: '2027-01-29', state: 'WAITING', shop_name: 'Corner Shop' };
    const w = world({ rpc: { deletion_code_confirm: good, deletion_mails_due: [mail()] } });
    expect(await w.post(ask)).toEqual({ code: 200, body: good });
    await w.settle();
    expect(w.mails.length).toBe(1);
    const no = world({ rpc: { deletion_code_confirm: { status: 'wrong' } } });
    expect((await no.post(ask)).body).toEqual({ status: 'wrong' });
    expect(no.later).toEqual([]);
  });
  it.each([['ticket', 'x'], ['code', '12345'], ['code', 123456], ['kind', 'ALL'], ['email', 'x']])('a bad %s never reaches the database', async (k, v) => {
    const w = world();
    expect((await w.post({ ...ask, [k]: v })).code).toBe(400);
    expect(w.calls).toEqual([]);
  });
  it('a database error says nothing of the reason', async () => {
    const w = world({ rpc: { deletion_code_confirm: { error: { message: 'relation x' } } } });
    expect(await w.post(ask)).toEqual({ code: 503, body: { status: 'unavailable' } });
  });
});

describe('taking back by the link', () => {
  it('the link in the mail works; a changed one does not reach the database', async () => {
    const w = world({ rpc: { deletion_mails_due: [mail()], deletion_take_back_by_link: { ok: true, already: false, kind: 'SHOP' } } });
    await sendWaiting(w.deps);
    const token = w.mails[0].text.match(/#take-back=(\S+)/)[1];
    expect(token).toBe(await takeBackToken(PEPPER, REQ));
    expect((await w.post({ action: 'take_back', token })).body).toEqual({ status: 'ok', kind: 'SHOP' });
    expect(w.calls.at(-1).fn).not.toBe('deletion_mail_result');
    const before = w.calls.filter((c) => c.fn === 'deletion_take_back_by_link').length;
    for (const bad of [`${TICKET}.${token.split('.')[1]}`, token.slice(0, -1), `${token}0`, REQ, `${REQ}.`, '', null]) {
      expect((await w.post({ action: 'take_back', token: bad })).body).toEqual({ status: 'refused', code: 'BAD_LINK' });
    }
    expect(w.calls.filter((c) => c.fn === 'deletion_take_back_by_link').length).toBe(before);
  });
  it('too late is said', async () => {
    const w = world({ rpc: { deletion_take_back_by_link: { ok: false, code: 'TOO_LATE' } } });
    expect((await w.post({ action: 'take_back', token: await takeBackToken(PEPPER, REQ) })).body).toEqual({ status: 'refused', code: 'TOO_LATE' });
  });
});

describe('the mail job', () => {
  it('needs its key', async () => {
    const w = world({ rpc: { deletion_cron_secret_ok: (a) => a.p_secret === 'right', deletion_mails_due: [] } });
    expect((await w.post({ action: 'cron' })).code).toBe(401);
    expect((await w.post({ action: 'cron' }, { 'x-cron-secret': 'wrong' })).code).toBe(401);
    expect(w.later).toEqual([]);
    expect((await w.post({ action: 'cron' }, { 'x-cron-secret': 'right' })).code).toBe(202);
    await w.settle();
    expect(w.calls.at(-1)).toEqual({ fn: 'deletion_mails_due', args: { p_limit: 20 } });
  });
  it('one failure does not stop the others, and every mail\'s result is recorded', async () => {
    const w = world({
      rpc: { deletion_mails_due: [mail({ mail_id: 1 }), mail({ mail_id: 2 }), mail({ mail_id: 3, ours: true, to: undefined, can_take_back: undefined })] },
      resend: (n) => (n === 1 ? new Response('no such one@example.test', { status: 422 }) : new Response('{}')),
    });
    expect(await sendWaiting(w.deps)).toEqual({ sent: 2, failed: 1 });
    const results = w.calls.filter((c) => c.fn === 'deletion_mail_result').map((c) => c.args);
    expect(results).toEqual([
      { p_mail_id: 1, p_ok: false, p_error: 'Resend 422: no such (address)' },
      { p_mail_id: 2, p_ok: true, p_error: null }, { p_mail_id: 3, p_ok: true, p_error: null }]);
    expect(w.mails.map((m) => m.key)).toEqual(['deletion-mail-1', 'deletion-mail-2', 'deletion-mail-3']);
    expect(w.mails[2].to).toEqual(['us@example.test']);
  });
  it('a missing setting is the recorded reason', async () => {
    const w = world({ env: { DELETION_CODE_PEPPER: PEPPER }, rpc: { deletion_mails_due: [mail(), mail({ ours: true, can_take_back: undefined })] } });
    await sendWaiting(w.deps);
    expect(w.calls.filter((c) => c.fn === 'deletion_mail_result').map((c) => c.args.p_error)).toEqual(['RESEND_API_KEY not set', 'DELETION_ALERT_EMAIL not set']);
  });
});

describe('the words', () => {
  const say = (over) => mailText(mail(over), 'https://x.test/#take-back=t');
  it('the date is the database\'s day', () => { expect(dayText('2027-01-01')).toBe('1 January 2027'); });
  it('the shop, to the owner who asked and to the other owner', () => {
    expect(say()).toMatchObject({ subject: 'Your shop will be deleted on 29 January 2027' });
    expect(say().text).toContain('You asked for this.');
    expect(say({ mine: false }).text).toContain('Owner One asked for this.');
    expect(say({ mine: false }).text).toContain('#take-back=t');
  });
  it('a staff login, to the staff and to the owner, who gets no link', () => {
    expect(say({ request_kind: 'LOGIN' }).subject).toBe('Your login will be deleted on 29 January 2027');
    const owner = say({ request_kind: 'LOGIN', mine: false, can_take_back: false });
    expect(owner.subject).toBe('A login of your shop will be deleted on 29 January 2027');
    expect(owner.text).not.toContain('http');
  });
  it('the reminders ask to open every phone, till and computer, for a shop only', () => {
    for (const kind of ['IN_7_DAYS', 'IN_1_DAY']) {
      expect(say({ kind }).text).toContain('every phone, till and computer');
      expect(say({ kind, request_kind: 'LOGIN' }).text).not.toContain('every phone');
    }
  });
  it('taken back: nothing will be deleted, and no link', () => {
    expect(say({ kind: 'TAKEN_BACK', can_take_back: false }).subject).toBe('Your shop will not be deleted');
    expect(say({ kind: 'TAKEN_BACK', can_take_back: false }).text).not.toContain('http');
  });
  it('no name in a subject or in our own copy; a typed name stays on one line', () => {
    for (const over of [{}, { mine: false }, { ours: true }, { request_kind: 'LOGIN', mine: false }]) expect(say(over).subject).not.toMatch(/Corner|Owner One/);
    expect(say({ ours: true }).text).not.toMatch(/Corner|Owner One|@/);
    expect(say({ mine: false, asked_by_name: 'A\r\nB' }).text).toContain('A B asked');
  });
});
