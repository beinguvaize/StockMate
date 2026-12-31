/**
 * The words of the mails about a deletion request (migration 20270308). Plain
 * text only: names in it were typed by people. The words say what the database
 * recorded, nothing about how long records are kept.
 */
export type DueMail = {
  mail_id: number;
  kind: "ASKED" | "TAKEN_BACK" | "IN_7_DAYS" | "IN_1_DAY";
  request_id: string;
  request_kind: "SHOP" | "LOGIN";
  due_on: string;
  ours: boolean;
  to?: string;
  mine?: boolean;
  shop_name?: string | null;
  asked_by_name?: string | null;
  can_take_back?: boolean;
};

const MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];

/** '2027-01-29' -> '29 January 2027', whatever timezone this runs in. */
export function dayText(iso: string): string {
  const [y, m, d] = String(iso).split("-").map(Number);
  return `${d} ${MONTHS[m - 1]} ${y}`;
}

/** The first 80, in whole characters as a reader sees them: an emoji is not cut in two. */
function upTo80(text: string): string {
  let out = "";
  for (const { segment } of new Intl.Segmenter().segment(text)) {
    if (out.length + segment.length > 80) break;
    out += segment;
  }
  return out.trim();
}

/**
 * A typed name, for a mail that comes from us: one line, not too long, nothing
 * a mail program would turn into a link ("evil.test" becomes "evil. test"), no
 * characters that are invisible or turn the text around. The two joiners
 * Malayalam is written with stay.
 */
const line = (v: unknown, otherwise: string) =>
  upTo80(String(v ?? "")
    .replace(/(?![\u200c\u200d])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/gu, " ")
    .replace(/\S*:\/\/\S*|\bwww[.\u3002\uff0e\uff61]\S*/giu, " ")
    .replace(/[.\u3002\uff0e\uff61](?=\p{L})/gu, ". ")
    .replace(/\s+/g, " ").trim()) || otherwise;

export function mailText(m: DueMail, takeBackLink: string): { subject: string; text: string } {
  const day = dayText(m.due_on);
  const shopRequest = m.request_kind === "SHOP";

  if (m.ours) {
    const what = { ASKED: "asked for", TAKEN_BACK: "taken back", IN_7_DAYS: "due within 7 days", IN_1_DAY: "due within 1 day" }[m.kind];
    return {
      subject: `bookledger: ${shopRequest ? "shop" : "login"} deletion ${what}`,
      text: `Request: ${m.request_id}\nDay: ${day}`,
    };
  }

  const shop = line(m.shop_name, "your shop");
  const who = line(m.asked_by_name, "Someone");
  // the subject shows on a locked phone: no names in it
  const thing = shopRequest ? "Your shop" : m.mine ? "Your login" : "A login of your shop";
  const what = shopRequest ? `The shop "${shop}"` : m.mine ? "Your bookledger login" : `The login of ${who} at "${shop}"`;
  const out: string[] = [];
  let subject: string;

  if (m.kind === "TAKEN_BACK") {
    subject = `${thing} will not be deleted`;
    out.push(`The request was taken back. ${what} will not be deleted. Everything stays as it is.`);
  } else {
    subject = `${thing} will be deleted on ${day}`;
    out.push(`${what} will be deleted on ${day}.`);
    if (m.kind === "ASKED") {
      out.push(m.mine ? "You asked for this." : `${who} asked for this.`, "It works as usual until that day.");
    }
    if (shopRequest && m.kind !== "ASKED") {
      out.push("Before that day, open bookledger on every phone, till and computer of the shop while it is online, so that bills waiting on them are saved.");
    }
    if (m.can_take_back) {
      out.push(`Changed your mind? Sign in and press "Take the request back" in Settings, or open this link before that day:\n${takeBackLink}`);
      if (shopRequest) out.push("Do not forward this mail: anyone with the link can take the request back.");
    }
    if (m.mine && m.kind === "ASKED") {
      out.push("Did not ask for this? Take it back and change your password.");
    }
  }
  return { subject, text: `${out.join("\n\n")}\n\nbookledger` };
}

export const codeText = (code: string, link: string) => ({
  subject: "Your bookledger code",
  text: `Your code is ${code}\n\nType it on the page where you asked to delete your account. It works for 10 minutes.\n\nOr open this link within 24 hours, no code needed:\n${link}\n\nDid not ask for this? Do nothing. Nothing is deleted without the code or the link. Do not give them to anyone.\n\nbookledger`,
});
