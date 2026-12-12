// Turns what the app's bridge sends (app/Sources/Tideline/Signal.swift) into observations: one per
// chat with new messages, carrying the latest few so the tide reads a conversation, not a line.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

export interface SignalRange {
  start?: number;
  length?: number;
  /** Signal's BodyRange.Style: 1 bold, 2 italic, 3 spoiler, 4 strikethrough, 5 monospace. */
  style?: number;
  /** The mentioned person's service id. */
  mention?: string;
}

export interface SignalMessage {
  rowid: number;
  id: string;
  conversationId: string;
  type?: string;
  sentAt?: number;
  sender?: string;
  body?: string;
  bodyRanges: SignalRange[];
  /** Who wrote the message this one replies to. */
  quoteAuthor?: string;
  /** Signal's own flag: the message @-mentions the user. */
  mentionsMe?: boolean;
  attachments: number;
  expireTimer: number;
  isViewOnce: boolean;
  isStory: boolean;
  deleted: boolean;
}

export interface SignalChat {
  id: string;
  /** "private", "group" or "note_to_self". */
  type: string;
  name: string;
  serviceId?: string;
  /** The user starred this chat in Settings as one that matters most. */
  priority?: boolean;
}

export interface SignalBatch {
  messages: SignalMessage[];
  /** The chosen chats among those asked for. */
  chats: SignalChat[];
  /** Senders and mentioned people, for their names. */
  people: SignalChat[];
  self?: { serviceId: string | null; name: string | null };
  maxRowid?: number;
  /** Ids of every chat the user chose. Empty until they choose some in Settings. */
  chosen: string[];
}

const SPOILER = 3;
const MONOSPACE = 5;
const MESSAGES_PER_CHAT = 12;
const MAX_TEXT = 500;

function truncate(text: string, max: number): string {
  return text.length <= max ? text : text.slice(0, max - 1) + "…";
}

/**
 * A message's text as Tideline keeps it: mentions get names, and spoilers and code (Signal's
 * monospace style, or ``` fences) are left out, since code never goes to the tide.
 */
export function renderText(
  m: SignalMessage,
  nameOf: (serviceId: string) => string | undefined,
): string {
  const body = m.body ?? "";
  const edits: { start: number; end: number; text: string }[] = [];
  for (const r of m.bodyRanges) {
    if (typeof r.start !== "number" || typeof r.length !== "number") continue;
    const text = r.mention
      ? `@${nameOf(r.mention) ?? "someone"}`
      : r.style === MONOSPACE
      ? "[code]"
      : r.style === SPOILER
      ? "[spoiler]"
      : null;
    if (text) edits.push({ start: r.start, end: r.start + r.length, text });
  }
  // From the end, so earlier offsets still hold; a range inside one already replaced is dropped.
  edits.sort((a, b) => b.start - a.start || b.end - a.end);
  let text = body;
  let floor = Infinity;
  for (const e of edits) {
    if (e.end > floor || e.start < 0 || e.end > body.length) continue;
    text = text.slice(0, e.start) + e.text + text.slice(e.end);
    floor = e.start;
  }
  text = redactCode(text).replace(/￼/g, "").trim();
  if (m.attachments > 0) {
    const note = m.attachments === 1 ? "[attachment]" : `[${m.attachments} attachments]`;
    text = text ? `${text} ${note}` : note;
  }
  return text;
}

/** Messages Tideline may keep: plain incoming and outgoing ones the sender didn't make ephemeral. */
export function usable(m: SignalMessage): boolean {
  return (m.type === "incoming" || m.type === "outgoing") && typeof m.sentAt === "number" &&
    !m.isStory && !m.deleted && !m.isViewOnce && !(m.expireTimer > 0);
}

export function toObservations(batch: SignalBatch): Observation[] {
  const me = batch.self?.serviceId ?? null;
  const names = new Map<string, string>();
  for (const p of [...batch.people, ...batch.chats]) {
    if (p.serviceId) names.set(p.serviceId, p.name);
  }
  const nameOf = (id: string) => id === me ? (batch.self?.name ?? "you") : names.get(id);

  const byChat = new Map<string, SignalMessage[]>();
  for (const m of batch.messages) {
    if (!usable(m)) continue;
    byChat.set(m.conversationId, [...(byChat.get(m.conversationId) ?? []), m]);
  }

  const out: Observation[] = [];
  for (const chat of batch.chats) {
    const messages = (byChat.get(chat.id) ?? []).sort((a, b) => a.sentAt! - b.sentAt!);
    const lines = messages.map((m) => {
      const fromYou = m.type === "outgoing";
      return {
        from: fromYou ? "you" : (m.sender && nameOf(m.sender)) ?? "someone",
        fromYou,
        at: new Date(m.sentAt!).toISOString(),
        text: renderText(m, nameOf),
      };
    }).filter((l) => l.text);
    if (lines.length === 0) continue;
    const last = lines.at(-1)!;

    const toYou = (m: SignalMessage) =>
      m.type === "incoming" &&
      (!!m.mentionsMe ||
        (!!me && (m.bodyRanges.some((r) => r.mention === me) || m.quoteAuthor === me)));
    const mentionsYou = messages.some(toYou);
    const kind = chat.type === "note_to_self"
      ? "note_to_self"
      : chat.type === "group"
      ? (mentionsYou ? "mention" : "group")
      : "direct";

    const actors = new Map<string, IdentityRef>();
    if (chat.type === "private" && chat.serviceId) {
      actors.set(chat.serviceId, { system: "signal", handle: chat.serviceId, name: chat.name });
    }
    for (const m of messages) {
      if (m.type !== "incoming" || !m.sender || m.sender === me || actors.has(m.sender)) continue;
      const name = nameOf(m.sender);
      actors.set(m.sender, { system: "signal", handle: m.sender, ...(name ? { name } : {}) });
    }

    const more = lines.length > 1 ? ` (+${lines.length - 1} more)` : "";
    const said = truncate(last.text, 240);
    const summary = kind === "note_to_self"
      ? `Note to self: ${said}${more}`
      : chat.type === "group"
      ? `${chat.name}, ${last.fromYou ? "you" : last.from}: ${said}${more}`
      : last.fromYou
      ? `You to ${chat.name}: ${said}${more}`
      : `${chat.name}: ${said}${more}`;

    out.push({
      sourceRef: `signal:chat/${chat.id}`,
      kind,
      occurredAt: last.at,
      actors: [...actors.values()].slice(0, 50),
      summary: truncate(summary, 1000),
      payload: {
        chat: chat.name,
        chatType: chat.type === "note_to_self"
          ? "note_to_self"
          : chat.type === "group"
          ? "group"
          : "direct",
        ...(chat.priority ? { priority: true } : {}),
        newMessages: lines.length,
        lastFromYou: last.fromYou,
        mentionsYou,
        messages: lines.slice(-MESSAGES_PER_CHAT).map(({ from, at, text }) => ({
          from,
          at,
          text: truncate(text, MAX_TEXT),
        })),
      },
    });
  }
  return out;
}
