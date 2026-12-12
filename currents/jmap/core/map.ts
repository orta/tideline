// Turns JMAP Email objects (RFC 8621) into observations: one per thread with new mail, carrying
// the latest few messages with quotes and signatures cut, so the tide reads what was said now.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

export interface JmapAddress {
  name?: string | null;
  email?: string | null;
}

/**
 * The headers that mark mail as bulk. RFC 8621 only allows the Text form for some headers:
 * List-Unsubscribe (RFC 2369) must be read raw or as URLs, and servers reject anything else.
 */
export const BULK_HEADERS = [
  "header:List-Id:asText",
  "header:List-Unsubscribe",
  "header:Precedence:asText",
  "header:Auto-Submitted:asText",
] as const;

/** What the first Email/get asks for: enough to sort mail, without bodies. */
export const EMAIL_PROPERTIES = [
  "id",
  "threadId",
  "mailboxIds",
  "keywords",
  "from",
  "to",
  "cc",
  "subject",
  "receivedAt",
  "preview",
  ...BULK_HEADERS,
];

export type JmapEmail =
  & {
    id: string;
    threadId: string;
    mailboxIds: Record<string, boolean>;
    keywords?: Record<string, boolean> | null;
    from?: JmapAddress[] | null;
    to?: JmapAddress[] | null;
    cc?: JmapAddress[] | null;
    subject?: string | null;
    receivedAt: string;
    preview?: string | null;
  }
  & { [K in (typeof BULK_HEADERS)[number]]?: string | null };

/** The second Email/get, only for mail worth reading: its text/plain parts. */
export interface JmapBody {
  id: string;
  textBody?: { partId?: string | null; type?: string | null }[] | null;
  bodyValues?: Record<string, { value: string; isTruncated?: boolean }> | null;
}

const MESSAGES_PER_THREAD = 5;
const MAX_TEXT = 600;
const NO_REPLY =
  /^(no[-_.]?reply|do[-_.]?not[-_.]?reply|notifications?|mailer[-_.]?daemon|postmaster|bounces?)([+._-][^@]*)?@/i;

function truncate(text: string, max: number): string {
  return text.length <= max ? text : text.slice(0, max - 1) + "…";
}

export function addressOf(a: JmapAddress | undefined | null): string | null {
  const email = a?.email?.trim().toLowerCase();
  return email && email.includes("@") ? email : null;
}

function nameOf(a: JmapAddress | undefined | null): string {
  return a?.name?.trim() || addressOf(a) || "someone";
}

/** Whether the user wrote it: it's in Sent, or it's from one of their addresses. */
export function isFromYou(e: JmapEmail, me: Set<string>, sentId?: string): boolean {
  if (sentId && e.mailboxIds[sentId]) return true;
  const from = addressOf(e.from?.[0]);
  return !!from && me.has(from);
}

/**
 * Why a message is bulk, or null for mail a person sent. Mailing lists, newsletters, receipts and
 * notifications all say so in their headers (RFC 2369, 2919, 3834) or come from a no-reply address.
 * The user gets a lot of these and reads them; none is a task, so none reaches the tide.
 */
export function bulkReason(e: JmapEmail): string | null {
  if (e["header:List-Id:asText"]?.trim()) return "mailing list";
  if (e["header:List-Unsubscribe"]?.trim()) return "newsletter";
  const precedence = e["header:Precedence:asText"]?.trim().toLowerCase();
  if (precedence && ["bulk", "list", "junk"].includes(precedence)) return "bulk";
  const auto = e["header:Auto-Submitted:asText"]?.trim().toLowerCase();
  if (auto && auto !== "no") return "automated";
  if (NO_REPLY.test(addressOf(e.from?.[0]) ?? "")) return "no-reply sender";
  return null;
}

/** Mail worth a tide's attention: not junk, not a draft, and from a person (or from the user). */
export function worthReading(e: JmapEmail, me: Set<string>, sentId?: string): boolean {
  if (e.keywords?.["$junk"] || e.keywords?.["$draft"]) return false;
  return isFromYou(e, me, sentId) || bulkReason(e) === null;
}

/**
 * Only what this message adds: quoted lines (`>`), everything from a reply's attribution line
 * ("On Tue, Sam wrote:") or an Outlook header block down, and the signature after `-- `.
 * A forward keeps a marker, since "can you handle this?" means little without knowing one was there.
 */
export function stripQuoted(text: string): string {
  const lines = text.replace(/\r\n?/g, "\n").split("\n");
  const out: string[] = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const t = line.trim();
    if (t.startsWith(">")) continue;
    if (line === "-- " || t === "--") break;
    if (/^-{2,}\s*Forwarded message\s*-{2,}$/i.test(t) || /^Begin forwarded message:$/i.test(t)) {
      out.push("[forwarded message]");
      break;
    }
    if (/^-{2,}\s*Original Message\s*-{2,}$/i.test(t) || /^_{20,}$/.test(t)) break;
    // "On …, Sam <sam@x.com> wrote:", which mail clients often wrap onto a second line.
    if (/^On\s/.test(t)) {
      const joined = `${t} ${(lines[i + 1] ?? "").trim()}`;
      if (/wrote:\s*$/i.test(t) || (joined.length < 300 && /wrote:\s*$/i.test(joined))) break;
    }
    // Outlook: From: … then Sent: or Date: within the next couple of lines.
    if (
      /^From:\s.+/.test(t) &&
      lines.slice(i + 1, i + 4).some((l) => /^(Sent|Date):\s/.test(l.trim()))
    ) {
      break;
    }
    out.push(line);
  }
  return out.join("\n").trim();
}

/**
 * A message's own text: its plain-text parts, minus quotes and code. HTML-only mail (rare from a
 * person) falls back to the server's preview rather than parsing markup.
 */
export function messageText(e: JmapEmail, body?: JmapBody): string {
  const parts = (body?.textBody ?? []).filter((p) => p.partId && p.type === "text/plain");
  const raw = parts.map((p) => body?.bodyValues?.[p.partId!]?.value ?? "").join("\n").trim();
  const text = raw ? stripQuoted(raw) : (e.preview ?? "");
  return truncate(redactCode(text).replace(/\s+/g, " ").trim(), MAX_TEXT);
}

function recipients(e: JmapEmail): string[] {
  return [...(e.to ?? []), ...(e.cc ?? [])].map(addressOf).filter((a): a is string => !!a);
}

/**
 * Whether the user is a named recipient. With nobody else on it, mail to an address Tideline
 * doesn't know yet (an alias, a custom domain) is still to the user.
 */
function toYou(e: JmapEmail, me: Set<string>): boolean {
  const to = (e.to ?? []).map(addressOf);
  if (to.some((a) => a && me.has(a))) return true;
  const all = recipients(e);
  return all.length === 1 && !me.has(all[0]) && !(e.cc ?? []).length;
}

/** Strips "Re:"/"Fwd:" so the title reads as the topic. */
function topic(subject: string | null | undefined): string {
  const s = (subject ?? "").replace(/\s+/g, " ").trim();
  return s.replace(/^((re|fwd?|aw|wg)\s*(\[\d+\])?:\s*)+/i, "") || "(no subject)";
}

export function toObservations(
  emails: JmapEmail[],
  bodies: Map<string, JmapBody>,
  me: Set<string>,
  sentId?: string,
): Observation[] {
  const byThread = new Map<string, JmapEmail[]>();
  for (const e of emails) byThread.set(e.threadId, [...(byThread.get(e.threadId) ?? []), e]);

  const out: Observation[] = [];
  for (const [threadId, list] of byThread) {
    const messages = [...new Map(list.map((e) => [e.id, e])).values()]
      .sort((a, b) => a.receivedAt.localeCompare(b.receivedAt));
    const lines = messages.map((e) => {
      const fromYou = isFromYou(e, me, sentId);
      return {
        from: fromYou ? "you" : nameOf(e.from?.[0]),
        fromYou,
        at: e.receivedAt,
        text: messageText(e, bodies.get(e.id)),
      };
    });
    const last = lines.at(-1)!;
    const incoming = messages.filter((e) => !isFromYou(e, me, sentId));
    const latestIn = incoming.at(-1);
    const kind = !latestIn ? "sent" : toYou(latestIn, me) ? "direct" : "cc";

    const actors = new Map<string, IdentityRef>();
    for (const e of incoming) {
      const a = addressOf(e.from?.[0]);
      if (!a || me.has(a) || actors.has(a)) continue;
      const name = e.from?.[0]?.name?.trim();
      actors.set(a, { system: "email", handle: a, ...(name ? { name: truncate(name, 200) } : {}) });
    }

    const subject = topic(messages.at(-1)?.subject);
    const more = lines.length > 1 ? ` (+${lines.length - 1} more)` : "";
    const said = last.text ? ` — "${truncate(last.text, 160)}"` : "";
    const sentTo = (messages.at(-1)?.to ?? []).map(nameOf).slice(0, 3).join(", ") || "someone";
    const summary = kind === "sent"
      ? `You to ${sentTo}: ${subject}${said}${more}`
      : `${last.fromYou ? "You" : last.from}: ${subject}${said}${more}`;

    const others = latestIn ? recipients(latestIn).filter((a) => !me.has(a)).length : 0;
    const flagged = messages.some((e) => e.keywords?.["$flagged"]);
    const answered = messages.some((e) => e.keywords?.["$answered"]);
    out.push({
      sourceRef: `jmap:thread/${threadId}`,
      kind,
      occurredAt: last.at,
      actors: [...actors.values()].slice(0, 50),
      summary: truncate(summary, 1000),
      payload: {
        subject,
        newMessages: lines.length,
        lastFromYou: last.fromYou,
        // Others the latest incoming message went to: many means it isn't personal.
        otherRecipients: others,
        ...(flagged ? { flagged: true } : {}),
        ...(answered ? { answered: true } : {}),
        messages: lines.slice(-MESSAGES_PER_THREAD).map(({ from, at, text }) => ({
          from,
          at,
          text,
        })),
      },
    });
  }
  return out.sort((a, b) => a.occurredAt.localeCompare(b.occurredAt));
}
