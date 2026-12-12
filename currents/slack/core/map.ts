// Turns what the app's bridge sends (app/Sources/Tideline/Slack.swift) into observations: one per
// conversation, and one per thread, with new messages, carrying the latest few so the tide reads
// a conversation, not a line.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

/**
 * A huddle (a Slack call), on the message that starts its thread. Lines typed in the huddle's chat
 * are replies in that thread.
 */
export interface SlackHuddle {
  /** Everyone who joined at some point, as member ids. */
  participants: string[];
  startedBy?: string;
  /** When it ended, in Unix seconds. It starts at its root message's ts. */
  end?: number;
  ended: boolean;
}

export interface SlackMessage {
  channel: string;
  /** Slack's message id: "seconds.micros", as a string. */
  ts: string;
  /** Set on replies (where it differs from ts) and on thread roots (where it equals ts). */
  threadTs?: string;
  user?: string;
  /** For bot messages, the name the bot posts as. */
  botName?: string;
  subtype?: string;
  /** Slack's mrkdwn, with <@U123> mentions and <url|label> links. */
  text: string;
  files: number;
  replyCount?: number;
  /** On thread roots: who has replied. */
  replyUsers?: string[];
  /** On a huddle's root message. */
  huddle?: SlackHuddle;
}

export interface SlackConversation {
  id: string;
  kind: "channel" | "private" | "im" | "mpim";
  /** "#eng", a person's name for a DM, or "Sam, Priya" for a group DM. */
  name: string;
  /** For a DM: the other person's member id. */
  user?: string;
  /** The user starred it in Settings (or in ext/channels.json) as mattering most. */
  priority?: boolean;
}

export interface SlackWorkspace {
  id: string;
  name: string;
  /** "https://acme.slack.com/", for permalinks. */
  url?: string;
  self?: { id: string; name?: string };
  /** The conversations asked for that were found. */
  conversations: SlackConversation[];
  /** Messages at or after the requested ts, oldest first. */
  messages: SlackMessage[];
  /** Roots of threads with replies in `messages`, when the root itself is older. */
  roots: SlackMessage[];
  /** Senders and mentioned people, for their names. */
  people: { id: string; name: string }[];
  /** Names in ext/channels.json that matched nothing. */
  unresolved?: string[];
}

export interface SlackBatch {
  workspaces: SlackWorkspace[];
  /** Team ids of the workspaces the user turned on. Empty until they turn some on in Settings. */
  chosen: string[];
  /** Workspaces asked for that are off, or that Slack has no cache for. */
  skipped?: string[];
}

const MESSAGES_PER_GROUP = 12;
/** A huddle's chat is short lines that each may be a to-do, so none should fall off. */
const MESSAGES_PER_HUDDLE = 30;
const HUDDLE_NAMES = 12;
const MAX_TEXT = 500;

/**
 * Kinds of message worth keeping. Joins, topic changes, huddle notices and the like are not: a
 * huddle's notice is kept only as the root of its chat's thread.
 */
const KEPT_SUBTYPES = new Set([
  "thread_broadcast",
  "bot_message",
  "me_message",
  "file_share",
  "slackbot_response",
]);

function truncate(text: string, max: number): string {
  return text.length <= max ? text : text.slice(0, max - 1) + "…";
}

/** Compares Slack timestamps exactly: as doubles they lose the last digit. */
export function compareTs(a: string, b: string): number {
  const [as, au = ""] = a.split(".");
  const [bs, bu = ""] = b.split(".");
  const d = Number(as) - Number(bs);
  if (d !== 0) return Math.sign(d);
  const ap = au.padEnd(6, "0"), bp = bu.padEnd(6, "0");
  return ap < bp ? -1 : ap > bp ? 1 : 0;
}

export function tsToIso(ts: string): string {
  return new Date(Number(ts.split(".")[0]) * 1000).toISOString();
}

export function tsFromMs(ms: number): string {
  return `${Math.floor(ms / 1000)}.000000`;
}

export function isReply(m: SlackMessage): boolean {
  return !!m.threadTs && m.threadTs !== m.ts;
}

/** Where new messages are tracked: the conversation, or the thread for replies. */
export function groupKey(m: SlackMessage): string {
  return isReply(m) ? `${m.channel}/${m.threadTs}` : m.channel;
}

const ENTITIES: Record<string, string> = { "&lt;": "<", "&gt;": ">", "&amp;": "&" };

/**
 * A message's text as Tideline keeps it: mentions get names, links keep their labels, and code
 * blocks are left out, since code never goes to the tide.
 */
export function renderText(m: SlackMessage, nameOf: (id: string) => string | undefined): string {
  let text = (m.text ?? "").replace(/<([^<>\n]+)>/g, (_whole, inner: string) => {
    const bar = inner.indexOf("|");
    const target = bar >= 0 ? inner.slice(0, bar) : inner;
    const label = bar >= 0 ? inner.slice(bar + 1) : "";
    if (target.startsWith("@")) return `@${label || nameOf(target.slice(1)) || "someone"}`;
    if (target.startsWith("#")) return `#${label || "channel"}`;
    if (target.startsWith("!subteam^")) return label || "@group";
    if (target === "!here" || target === "!channel" || target === "!everyone") {
      return `@${target.slice(1)}`;
    }
    if (target.startsWith("!")) return label; // dates and the like carry their fallback as label
    if (target.startsWith("mailto:")) return label || target.slice(7);
    return label || target;
  });
  text = text.replace(/&(lt|gt|amp);/g, (e) => ENTITIES[e]);
  text = redactCode(text).trim();
  if (m.files > 0) {
    const note = m.files === 1 ? "[attachment]" : `[${m.files} attachments]`;
    text = text ? `${text} ${note}` : note;
  }
  return text;
}

/** Messages Tideline may keep: ordinary ones, bots, broadcasts. Not joins, edits or tombstones. */
export function usable(m: SlackMessage): boolean {
  return (!m.subtype || KEPT_SUBTYPES.has(m.subtype)) && typeof m.ts === "string" &&
    (!!m.text?.trim() || m.files > 0);
}

/**
 * Slack's own link to a message. The macOS app opens it in Slack Desktop when that's installed
 * (app/Sources/Tideline/ItemLink.swift); elsewhere it opens in a browser.
 */
export function permalink(ws: SlackWorkspace, m: SlackMessage): string {
  const base = ws.url && ws.url.startsWith("https://")
    ? ws.url.replace(/\/?$/, "/")
    : `https://app.slack.com/client/${ws.id}/`;
  const link = `${base}archives/${m.channel}/p${m.ts.replace(".", "")}`;
  return isReply(m) ? `${link}?thread_ts=${m.threadTs}&cid=${m.channel}` : link;
}

/** What the tide reads about a huddle: whether the user was in it, with whom, and if it's over. */
function huddleView(
  h: SlackHuddle,
  youWereIn: boolean,
  me: string | undefined,
  who: (id: string) => string,
) {
  const others = h.participants.filter((id) => id !== me);
  return {
    youWereIn,
    with: others.slice(0, HUDDLE_NAMES).map(who),
    ...(others.length > HUDDLE_NAMES ? { andMore: others.length - HUDDLE_NAMES } : {}),
    ...(!h.ended
      ? { ongoing: true }
      : h.end
      ? { endedAt: new Date(h.end * 1000).toISOString() }
      : {}),
  };
}

function conversationType(c: SlackConversation): string {
  return c.kind === "im"
    ? "direct"
    : c.kind === "mpim"
    ? "group_dm"
    : c.kind === "private"
    ? "private_channel"
    : "channel";
}

/**
 * One observation per conversation (top-level messages) and per thread (replies), from the
 * messages in `fresh` only: the rest of the batch is context the current has already seen.
 */
export function toObservations(batch: SlackBatch, fresh: Set<SlackMessage>): Observation[] {
  const out: Observation[] = [];
  for (const ws of batch.workspaces) {
    const me = ws.self?.id;
    const names = new Map(ws.people.map((p) => [p.id, p.name]));
    const nameOf = (id: string) => id === me ? (ws.self?.name ?? "you") : names.get(id);
    const convs = new Map(ws.conversations.map((c) => [c.id, c]));
    const roots = new Map<string, SlackMessage>();
    for (const m of [...ws.roots, ...ws.messages]) {
      if (m.threadTs === m.ts || m.huddle) roots.set(`${m.channel}/${m.ts}`, m);
    }

    const groups = new Map<string, SlackMessage[]>();
    for (const m of ws.messages) {
      if (!fresh.has(m) || !usable(m) || !convs.has(m.channel)) continue;
      const key = groupKey(m);
      groups.set(key, [...(groups.get(key) ?? []), m]);
    }

    for (const [key, messages] of groups) {
      messages.sort((a, b) => compareTs(a.ts, b.ts));
      const conv = convs.get(messages[0].channel)!;
      const thread = isReply(messages[0]) ? messages[0].threadTs! : undefined;
      const root = thread ? roots.get(key) : undefined;
      const huddle = root?.huddle;

      const from = (m: SlackMessage) =>
        m.user === me && me
          ? "you"
          : (m.user && nameOf(m.user)) ?? m.botName ?? (m.user ? "someone" : "a bot");
      const who = (id: string) => (id === me ? "you" : nameOf(id) ?? "someone");
      const lines = messages.map((m) => ({
        from: from(m),
        fromYou: !!me && m.user === me,
        at: tsToIso(m.ts),
        text: renderText(m, nameOf),
      })).filter((l) => l.text);
      if (lines.length === 0) continue;
      const last = lines.at(-1)!;

      const mentionsYou = !!me &&
        messages.some((m) => m.user !== me && (m.text ?? "").includes(`<@${me}`));
      const youReplied = !!thread && !!me &&
        ws.messages.some((m) => m.user === me && m.threadTs === thread && m.channel === conv.id);
      // Typing in a huddle's chat counts as being in it, for when the cache lacks who joined.
      const inHuddle = !!me && !!huddle && (huddle.participants.includes(me) || youReplied);
      // Your thread: you started it, replied in it before or now, or were in its huddle.
      const yourThread = !!thread && !!me &&
        (root?.user === me || !!root?.replyUsers?.includes(me) || youReplied || inHuddle);
      const kind = conv.kind === "im"
        ? "direct"
        : mentionsYou
        ? "mention"
        : huddle
        ? "huddle"
        : yourThread && !last.fromYou
        ? "thread_reply"
        : conv.kind === "mpim"
        ? "group_dm"
        : "channel";

      const actors = new Map<string, IdentityRef>();
      if (conv.kind === "im" && conv.user && conv.user !== me) {
        actors.set(conv.user, { system: "slack", handle: conv.user, name: conv.name });
      }
      for (const m of messages) {
        if (!m.user || m.user === me || actors.has(m.user)) continue;
        const name = nameOf(m.user);
        actors.set(m.user, { system: "slack", handle: m.user, ...(name ? { name } : {}) });
      }

      const more = lines.length > 1 ? ` (+${lines.length - 1} more)` : "";
      const said = truncate(last.text, 240);
      const place = conv.kind === "mpim" ? `Group DM (${conv.name})` : conv.name;
      const where = huddle ? `Huddle chat in ${place}` : thread ? `Thread in ${place}` : place;
      const summary = conv.kind === "im" && !thread
        ? (last.fromYou ? `You to ${conv.name}: ${said}${more}` : `${conv.name}: ${said}${more}`)
        : `${where}, ${last.from}: ${said}${more}`;

      const rootText = root && usable(root) ? renderText(root, nameOf) : "";
      out.push({
        sourceRef: thread ? `slack:${ws.id}/${conv.id}/${thread}` : `slack:${ws.id}/${conv.id}`,
        kind,
        occurredAt: last.at,
        actors: [...actors.values()].slice(0, 50),
        summary: truncate(summary, 1000),
        payload: {
          workspace: ws.name,
          conversation: conv.name,
          conversationType: conversationType(conv),
          ...(conv.priority ? { priority: true } : {}),
          ...(thread
            ? {
              thread: {
                ...(root
                  ? {
                    from: huddle?.startedBy ? who(huddle.startedBy) : from(root),
                    at: tsToIso(root.ts),
                  }
                  : {}),
                ...(rootText ? { text: truncate(rootText, MAX_TEXT) } : {}),
                yours: yourThread,
                ...(huddle ? { huddle: huddleView(huddle, inHuddle, me, who) } : {}),
              },
            }
            : {}),
          newMessages: lines.length,
          lastFromYou: last.fromYou,
          mentionsYou,
          url: permalink(ws, messages.at(-1)!),
          messages: lines.slice(-(huddle ? MESSAGES_PER_HUDDLE : MESSAGES_PER_GROUP)).map((
            { from, at, text },
          ) => ({ from, at, text: truncate(text, MAX_TEXT) })),
        },
      });
    }
  }
  return out;
}
