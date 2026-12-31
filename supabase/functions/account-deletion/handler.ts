/**
 * account-deletion: the public "delete your account" page, and the mails about
 * deletion requests (migration 20270308). The database decides everything; this
 * file makes the code, keeps addresses out of the database's rows (keyed
 * hashes) and sends mail. It deletes nothing.
 *
 * POST, JSON body with an action:
 *   start      {email}                                 -> {status: "ok", ticket}
 *   confirm    {ticket, email, code, kind, shop_name}  -> ok | wrong | refused
 *              {link, kind, shop_name}  the link in the code's mail, for 24 hours
 *   take_back  {token}  the link in our mail           -> ok | refused
 *   cron       header x-cron-secret                    sends the waiting mails
 *
 * start never tells whether the email has a login: known or not, the answer,
 * the limits and the work done before answering are the same. The code is
 * mailed after the answer has gone. Because of that a mail that fails cannot be
 * shown on the page; it is in the log (without the address).
 *
 * "limit: day" can be a stranger's doing: the page then says to use the link in
 * the last mail we sent, or the app, and names our support address. Past the
 * day's total of people a new person was told "ok" and has no mail to look for.
 *
 * Settings, by NAME: RESEND_API_KEY; DELETION_CODE_PEPPER (32 characters or
 * more; changing it ends the codes and take-back links already mailed);
 * DELETION_ALERT_EMAIL (our own copy; comma-separated for several);
 * optional DELETION_MAIL_FROM and DELETION_PAGE_URL.
 */
import { codeText, type DueMail, mailText } from "./mails.ts";

export type Deps = {
  env: (k: string) => string | undefined;
  // deno-lint-ignore no-explicit-any
  rpc: (fn: string, args: Record<string, unknown>) => PromiseLike<{ data: any; error: { message: string } | null }>;
  fetch: typeof fetch;
  /** Runs on after the answer has gone (EdgeRuntime.waitUntil). */
  background: (p: Promise<unknown>) => void;
  log: (event: string, fields?: Record<string, unknown>) => void;
};

const RESEND_API = "https://api.resend.com/emails";
const DEFAULT_FROM = "bookledger <noreply@bookledger.in>";
const DEFAULT_PAGE = "https://bookledger.in/delete-account";
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const EMAIL = /^[^\s@<>,;"]+@[^\s@<>,;"]+\.[^\s@<>,;"]+$/;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const out = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "content-type": "application/json", "cache-control": "no-store" } });

/** An error as we log and store it: no address in it. */
const reason = (e: unknown) =>
  String((e as Error)?.message ?? e).replace(/[^\s@<>"']+@[^\s@<>"']+/g, "(address)").slice(0, 300);

async function keyed(pepper: string, text: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", enc.encode(pepper), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(text)));
  return Array.from(sig, (b) => b.toString(16).padStart(2, "0")).join("");
}

function same(a: string, b: string): boolean {
  let diff = a.length ^ b.length;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i % (b.length || 1));
  return diff === 0;
}

/** What counts as one connection: an IPv4 address, or an IPv6 network (/64), which one person has whole. */
export function connectionOf(ip: string): string {
  const v4 = ip.match(/^(?:::ffff:)?(\d+\.\d+\.\d+\.\d+)$/i);
  if (v4) return v4[1];
  if (!ip.includes(":")) return ip;
  const [head, tail] = ip.toLowerCase().split("%")[0].split("::");
  const groups = (t?: string) => (t ? t.split(":") : []);
  const first = groups(head), last = groups(tail);
  const all = tail === undefined ? first : [...first, ...Array(Math.max(0, 8 - first.length - last.length)).fill("0"), ...last];
  return all.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":");
}

/** Six digits, each code equally likely. */
export function newCode(): string {
  const n = new Uint32Array(1);
  do crypto.getRandomValues(n); while (n[0] >= 4_294_000_000);
  return String(n[0] % 1_000_000).padStart(6, "0");
}

/** An id only our mail can have named, for one use: "take_back" or "confirm". */
export const signed = async (pepper: string, use: string, id: string) => `${id}.${await keyed(pepper, `${use}:${id}`)}`;

/** The id in a signed link, or null. */
async function idIn(token: unknown, pepper: string, use: string): Promise<string | null> {
  if (typeof token !== "string") return null;
  const id = token.split(".")[0];
  return UUID.test(id) && same(token, await signed(pepper, use, id)) ? id : null;
}

/** After the #, so it stays out of web server logs. */
const pageLink = (deps: Deps, what: string, token: string) => `${deps.env("DELETION_PAGE_URL") || DEFAULT_PAGE}#${what}=${token}`;

async function sendMail(deps: Deps, to: string[], mail: { subject: string; text: string }, once: string): Promise<void> {
  const key = deps.env("RESEND_API_KEY");
  if (!key) throw new Error("RESEND_API_KEY not set");
  const res = await deps.fetch(RESEND_API, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${key}`,
      "Idempotency-Key": once, // sent again after a lost answer, it is mailed once (Resend keeps it 24 hours)
    },
    body: JSON.stringify({ from: deps.env("DELETION_MAIL_FROM") || DEFAULT_FROM, to, ...mail }),
    signal: AbortSignal.timeout(8_000),
  });
  if (!res.ok) throw new Error(`Resend ${res.status}: ${(await res.text().catch(() => "")).slice(0, 200)}`);
  await res.body?.cancel();
}

/**
 * Sends what is waiting. One that fails keeps its reason and is tried again
 * later. Handed out five at a time, so with a slow mail service each is still
 * sent well within the 5 minutes the database holds it for us; no new five
 * after 45 seconds, the next run goes on.
 */
export async function sendWaiting(deps: Deps): Promise<{ sent: number; failed: number }> {
  const done = { sent: 0, failed: 0 };
  const until = Date.now() + 45_000;
  // An empty answer is not the end: mails to logins without an address are
  // dropped by the database as it hands out, five at a time.
  let empty = 0;
  while (empty < 10 && Date.now() < until) {
    const due = await deps.rpc("deletion_mails_due", { p_limit: 5 });
    if (due.error) {
      deps.log("mails_due_failed", { error: reason(due.error) });
      break;
    }
    if (!due.data?.length) {
      empty++;
      continue;
    }
    empty = 0;
    await sendThese(deps, due.data as DueMail[], done);
  }
  return done;
}

async function sendThese(deps: Deps, mails: DueMail[], done: { sent: number; failed: number }): Promise<void> {
  for (const m of mails) {
    let error: string | null = null;
    try {
      const to = m.ours
        ? (deps.env("DELETION_ALERT_EMAIL") ?? "").split(",").map((s) => s.trim()).filter((s) => s.includes("@"))
        : [m.to ?? ""];
      if (!to.length) throw new Error("DELETION_ALERT_EMAIL not set");
      let link = "";
      if (m.can_take_back) {
        const pepper = deps.env("DELETION_CODE_PEPPER");
        if (!pepper) throw new Error("DELETION_CODE_PEPPER not set");
        link = pageLink(deps, "take-back", await signed(pepper, "take_back", m.request_id));
      }
      await sendMail(deps, to, mailText(m, link), `deletion-mail-${m.mail_id}`);
    } catch (e) {
      error = reason(e);
    }
    if (error) done.failed++; else done.sent++;
    const kept = await deps.rpc("deletion_mail_result", { p_mail_id: m.mail_id, p_ok: !error, p_error: error });
    if (error || kept.error) deps.log("mail", { mail_id: m.mail_id, error, not_recorded: kept.error ? reason(kept.error) : undefined });
  }
}

const inBackground = (deps: Deps, event: string, p: Promise<unknown>) =>
  deps.background(p.catch((e) => deps.log(event, { error: reason(e) })));

export async function handle(req: Request, deps: Deps): Promise<Response> {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  if (req.method !== "POST") return out({ status: "bad_request" }, 405);
  // deno-lint-ignore no-explicit-any
  let body: any;
  try {
    const raw = await req.text();
    body = raw.length > 4000 ? null : JSON.parse(raw);
  } catch { body = null; }
  if (!body || typeof body !== "object") return out({ status: "bad_request" }, 400);

  if (body.action === "cron") {
    const given = req.headers.get("x-cron-secret");
    const ok = given ? await deps.rpc("deletion_cron_secret_ok", { p_secret: given }) : null;
    if (ok?.error) deps.log("cron_key_check_failed", { error: reason(ok.error) });
    if (ok?.data !== true) return out({ status: "unauthorized" }, 401);
    inBackground(deps, "cron_failed", sendWaiting(deps));
    return out({ status: "started" }, 202);
  }

  const pepper = deps.env("DELETION_CODE_PEPPER") ?? "";
  if (pepper.length < 32 || !deps.env("RESEND_API_KEY")) {
    deps.log("not_set_up", { pepper: pepper.length >= 32, mail_key: !!deps.env("RESEND_API_KEY") });
    return out({ status: "unavailable" }, 503);
  }
  // the same answer whatever went wrong in the database: the reason is ours to read
  const failed = (event: string, error: { message: string }) => {
    deps.log(event, { error: reason(error) });
    return out({ status: "unavailable" }, 503);
  };
  const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
  const goodEmail = email.length <= 254 && EMAIL.test(email);

  if (body.action === "start") {
    if (!goodEmail) return out({ status: "bad_email" }, 400);
    const code = newCode();
    // set by the platform's edge; the first of x-forwarded-for can be made up by the caller
    const ip = req.headers.get("cf-connecting-ip") || (req.headers.get("x-forwarded-for") ?? "").split(",").pop()!.trim() || "unknown";
    const r = await deps.rpc("deletion_code_start", {
      p_email: email,
      p_email_hash: await keyed(pepper, `email:${email}`),
      p_ip_hash: await keyed(pepper, `ip:${connectionOf(ip)}`),
      p_code_hash: await keyed(pepper, `code:${email}:${code}`),
    });
    if (r.error) return failed("start_failed", r.error);
    if (r.data?.status !== "ok") return out({ status: "limit", limit: r.data?.status }, 429);
    const { ticket, send, held } = r.data;
    if (held) deps.log("code_mail_held", { why: "the day's total of people was reached; someone who asked got no code" });
    inBackground(deps, "code_mail_failed", (async () => {
      const link = pageLink(deps, "confirm", await signed(pepper, "confirm", ticket));
      if (send) await sendMail(deps, [email], codeText(code, link), `deletion-code-${ticket}`);
    })());
    return out({ status: "ok", ticket });
  }

  if (body.action === "confirm") {
    if (!["SHOP", "LOGIN"].includes(body.kind)) return out({ status: "bad_request" }, 400);
    const asked = { p_kind: body.kind, p_shop_name: typeof body.shop_name === "string" ? body.shop_name.slice(0, 300) : null };
    let proof: Record<string, unknown>;
    if (body.link !== undefined) {
      const ticket = await idIn(body.link, pepper, "confirm");
      if (!ticket) return out({ status: "wrong" });
      proof = { p_ticket: ticket, p_email_hash: null, p_code_hash: null, p_by_link: true };
    } else {
      const code = typeof body.code === "string" ? body.code.replace(/\s/g, "") : "";
      if (!goodEmail || !UUID.test(String(body.ticket)) || !/^\d{6}$/.test(code)) return out({ status: "bad_request" }, 400);
      proof = {
        p_ticket: body.ticket,
        p_email_hash: await keyed(pepper, `email:${email}`),
        p_code_hash: await keyed(pepper, `code:${email}:${code}`),
        p_by_link: false,
      };
    }
    const r = await deps.rpc("deletion_code_confirm", { ...proof, ...asked });
    if (r.error) return failed("confirm_failed", r.error);
    if (r.data?.status === "ok") inBackground(deps, "mails_failed", sendWaiting(deps));
    return out(r.data);
  }

  if (body.action === "take_back") {
    const id = await idIn(body.token, pepper, "take_back");
    if (!id) return out({ status: "refused", code: "BAD_LINK" });
    const r = await deps.rpc("deletion_take_back_by_link", { p_request_id: id });
    if (r.error) return failed("take_back_failed", r.error);
    if (!r.data?.ok) return out({ status: "refused", code: r.data?.code });
    if (!r.data.already) inBackground(deps, "mails_failed", sendWaiting(deps));
    return out({ status: "ok", kind: r.data.kind });
  }
  return out({ status: "bad_request" }, 400);
}
