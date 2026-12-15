// Turns what the app's bridge sends (app/Sources/Tideline/IMessage.swift) into observations: one
// per chat with new messages, carrying the latest few so the tide reads a conversation, not a line.
// Numbers and addresses never reach here: people and chats arrive as opaque ids, with names from
// the user's Contacts when there are any.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

export interface IMessage {
  rowid: number;
  /** The chat's opaque id. */
  chat: string;
  /** Unix milliseconds. */
  sentAt?: number;
  fromMe: boolean;
  /** The sender's opaque id. Absent on the user's own messages. */
  sender?: string;
  /** As Messages keeps it: U+FFFC stands where each attachment was. */
  text?: string;
  attachments: number;
  audio?: boolean;
  /** A tapback (❤️, 👍, …) on another message, or one taken back. */
  reaction?: boolean;
  /** Someone joined, left or renamed the chat. */
  event?: boolean;
  /** The sender unsent it. */
  retracted?: boolean;
  /** Written with Send Later and not sent yet. */
  scheduled?: boolean;
  /** An inline reply to one of the user's messages. */
  replyToMe?: boolean;
  /** @-mentions the user. */
  mentionsMe?: boolean;
  /** "iMessage", "SMS" or "RCS". */
  service?: string;
}

export interface IMessageChat {
  id: string;
  type: "direct" | "group" | "note_to_self";
  /** A contact's name, or the group's, or "Unknown contact". Never a number or address. */
  name: string;
  /** In a direct chat, the other person's opaque id. */
  handle?: string;
  /** "SMS" or "RCS" for a chat that has never been iMessage. */
  service?: string;
  /** The user starred this chat in Settings as one that matters most. */
  priority?: boolean;
}

export interface IMessagePerson {
  handle: string;
  /** From Contacts. Absent for someone the user hasn't saved. */
  name?: string;
}

export interface IMessageBatch {
  messages: IMessage[];
  /** The chosen chats among those asked for. */
  chats: IMessageChat[];
  /** Senders and the other person in each direct chat, for their names. */
  people: IMessagePerson[];
  /** The user's own handles, as opaque ids, and their name from their Contacts card. */
  self?: { handles: string[]; name: string | null };
  maxRowid?: number;
  /** Ids of every chat the user chose. Empty until they choose some in Settings. */
  chosen: string[];
}

const MESSAGES_PER_CHAT = 12;
const MAX_TEXT = 500;
/** Messaging yourself stores the message twice, sent and received, a moment apart. */
const ECHO_MS = 120_000;

function truncate(text: string, max: number): string {
  return text.length <= max ? text : text.slice(0, max - 1) + "…";
}

/** A message's text as Tideline keeps it: attachments as a note, and code left out. */
export function renderText(m: IMessage): string {
  let text = redactCode(m.text ?? "").replace(/￼/g, "").trim();
  const note = m.audio
    ? "[voice message]"
    : m.attachments === 1
    ? "[attachment]"
    : m.attachments > 1
    ? `[${m.attachments} attachments]`
    : "";
  if (note) text = text ? `${text} ${note}` : note;
  return text;
}

/** Messages Tideline may keep: ones people wrote, still there, and sent. */
export function usable(m: IMessage): boolean {
  return typeof m.sentAt === "number" && !m.reaction && !m.event && !m.retracted &&
    !m.scheduled;
}

export function toObservations(batch: IMessageBatch): Observation[] {
  const names = new Map<string, string>();
  for (const p of batch.people) if (p.name) names.set(p.handle, p.name);

  const byChat = new Map<string, IMessage[]>();
  for (const m of batch.messages) {
    if (!usable(m)) continue;
    byChat.set(m.chat, [...(byChat.get(m.chat) ?? []), m]);
  }

  const out: Observation[] = [];
  for (const chat of batch.chats) {
    const messages = (byChat.get(chat.id) ?? []).sort((a, b) =>
      a.sentAt! - b.sentAt! || a.rowid - b.rowid
    );
    const noteToSelf = chat.type === "note_to_self";
    const fromName = (m: IMessage) =>
      (m.sender && names.get(m.sender)) ??
        (chat.type === "direct" ? chat.name : "someone");

    const lines: { from: string; fromYou: boolean; at: string; text: string; ms: number }[] = [];
    for (const m of messages) {
      const text = renderText(m);
      if (!text) continue;
      // In a chat with yourself every message is yours, and each comes back as a received copy.
      const fromYou = m.fromMe || noteToSelf;
      const prev = lines.at(-1);
      if (noteToSelf && prev && prev.text === text && m.sentAt! - prev.ms < ECHO_MS) continue;
      lines.push({
        from: fromYou ? "you" : fromName(m),
        fromYou,
        at: new Date(m.sentAt!).toISOString(),
        text,
        ms: m.sentAt!,
      });
    }
    if (lines.length === 0) continue;
    const last = lines.at(-1)!;

    const mentionsYou = !noteToSelf &&
      messages.some((m) => !m.fromMe && (!!m.mentionsMe || !!m.replyToMe));
    const kind = noteToSelf
      ? "note_to_self"
      : chat.type === "group"
      ? (mentionsYou ? "mention" : "group")
      : "direct";

    const actors = new Map<string, IdentityRef>();
    const actor = (handle: string) => {
      if (actors.has(handle)) return;
      const name = names.get(handle);
      actors.set(handle, { system: "imessage", handle, ...(name ? { name } : {}) });
    };
    if (chat.type === "direct" && chat.handle) actor(chat.handle);
    if (!noteToSelf) {
      for (const m of messages) if (!m.fromMe && m.sender) actor(m.sender);
    }

    const more = lines.length > 1 ? ` (+${lines.length - 1} more)` : "";
    const said = truncate(last.text, 240);
    const summary = noteToSelf
      ? `Note to self: ${said}${more}`
      : chat.type === "group"
      ? `${chat.name}, ${last.fromYou ? "you" : last.from}: ${said}${more}`
      : last.fromYou
      ? `You to ${chat.name}: ${said}${more}`
      : `${chat.name}: ${said}${more}`;

    out.push({
      sourceRef: `imessage:chat/${chat.id}`,
      kind,
      occurredAt: last.at,
      actors: [...actors.values()].slice(0, 50),
      summary: truncate(summary, 1000),
      payload: {
        chat: chat.name,
        chatType: chat.type,
        ...(chat.service && chat.service !== "iMessage" ? { service: chat.service } : {}),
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
