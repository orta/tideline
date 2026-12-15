// Turns what the app's bridge sends (app/Sources/Tideline/Discord.swift) into observations: one
// per channel, thread or DM with new messages, carrying the latest few so the tide reads a
// conversation, not a line.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

export interface DiscordUser {
  id: string;
  name: string;
}

export interface DiscordMessage {
  /** A snowflake: its order is its time. */
  id: string;
  channel: string;
  at: string;
  author: string;
  /** Their display name, else their username. */
  authorName: string;
  /** A bot, or a webhook posting as one. */
  bot?: boolean;
  /** Discord's message type, when not 0: 19 a reply, 20 and 23 command output, 21 a thread's starter. */
  type?: number;
  /** Discord's markdown, with <@id> mentions and <#id> channel links. */
  text: string;
  attachments?: number;
  mentions?: DiscordUser[];
  /** @everyone or @here. */
  mentionsEveryone?: boolean;
  /** The message this one replies to; on a thread's starter, the message that started it. */
  replyTo?: { id?: string; author?: string; authorName?: string; text: string };
  /** The thread this message started. */
  thread?: string;
  edited?: boolean;
  forwarded?: boolean;
  sticker?: string;
  poll?: string;
}

export interface DiscordChannel {
  id: string;
  /** A forum holds no messages: each post in it is a thread, with `forum` set. */
  kind: "text" | "thread" | "direct" | "group" | "forum";
  /** Without "#". Unknown until Tideline has seen it in Discord's window or in a cached response. */
  name?: string;
  /** For a thread: the channel it's in. */
  parent?: string;
  parentName?: string;
  /** For a thread: it's a post in a forum. */
  forum?: boolean;
  /** For a thread: who started it. */
  owner?: string;
  /** For a DM: the other people who wrote, most recent first. */
  people?: string[];
  /** The user starred it in Settings (or in ext/channels.json) as mattering most. */
  priority?: boolean;
  /** When Discord last loaded messages here: the user had it open then. */
  fetchedAt?: string;
}

export interface DiscordServer {
  /** A guild id, or "@me" for direct messages. */
  id: string;
  name?: string;
  /** The channels asked for that were found. */
  channels: DiscordChannel[];
  /** Messages at or after the requested time, oldest first. */
  messages: DiscordMessage[];
  /** Names in ext/channels.json that matched nothing. */
  unresolved?: string[];
}

export interface DiscordBatch {
  servers: DiscordServer[];
  /** The servers the user turned on ("@me" for DMs). Empty until they turn some on in Settings. */
  chosen: string[];
  /** Servers asked for that are off, or that Discord has nothing cached for. */
  skipped?: string[];
  self?: { id: string; name?: string | null };
}

const MESSAGES_PER_CHANNEL = 12;
const MAX_TEXT = 500;
const DISCORD_EPOCH = 1420070400000n;

function truncate(text: string, max: number): string {
  return text.length <= max ? text : text.slice(0, max - 1) + "…";
}

/** Snowflakes compare as numbers; they're too big for doubles. */
export function compareId(a: string, b: string): number {
  if (a.length !== b.length) return a.length < b.length ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}

/** The smallest snowflake made at or after a time. */
export function idFromMs(ms: number): string {
  return ((BigInt(Math.max(0, Math.floor(ms))) - DISCORD_EPOCH) << 22n).toString();
}

/** Plain messages, replies and command output: not joins, pins, boosts or a thread's starter. */
export function usable(m: DiscordMessage): boolean {
  return [0, 19, 20, 23].includes(m.type ?? 0) &&
    (!!m.text.trim() || (m.attachments ?? 0) > 0 || !!m.sticker || !!m.poll);
}

/**
 * A message's text as Tideline keeps it: mentions and channel links get names, custom emoji and
 * timestamps read as text, and code and spoilers are left out.
 */
export function renderText(
  m: Pick<DiscordMessage, "text" | "mentions" | "attachments" | "sticker" | "poll" | "forwarded">,
  nameOf: (id: string) => string | undefined,
  channelName: (id: string) => string | undefined = () => undefined,
): string {
  const named = new Map((m.mentions ?? []).map((u) => [u.id, u.name]));
  let text = redactCode(m.text ?? "")
    .replace(/\|\|[\s\S]+?\|\|/g, "[spoiler]")
    .replace(/<@!?(\d+)>/g, (_w, id: string) => `@${named.get(id) ?? nameOf(id) ?? "someone"}`)
    .replace(/<@&\d+>/g, "@role")
    .replace(/<#(\d+)>/g, (_w, id: string) => `#${channelName(id) ?? "channel"}`)
    .replace(/<a?:(\w+):\d+>/g, ":$1:")
    .replace(/<\/([\w -]+):\d+>/g, "/$1")
    .replace(/<t:(-?\d+)(?::[tTdDfFR])?>/g, (_w, secs: string) => {
      const d = new Date(Number(secs) * 1000);
      return isNaN(d.getTime())
        ? "a date"
        : `${d.toISOString().slice(0, 16).replace("T", " ")} UTC`;
    })
    .trim();
  if (m.forwarded && text) text = `Forwarded: ${text}`;
  const notes = [
    (m.attachments ?? 0) === 1
      ? "[attachment]"
      : (m.attachments ?? 0) > 1
      ? `[${m.attachments} attachments]`
      : "",
    m.sticker ? `[sticker: ${m.sticker}]` : "",
    m.poll ? `[poll: ${m.poll}]` : "",
  ].filter(Boolean);
  return [text, ...notes].filter(Boolean).join(" ");
}

/** Discord's link to a message; the macOS app opens it in Discord when that's installed. */
export function permalink(server: DiscordServer, m: DiscordMessage): string {
  return `https://discord.com/channels/${server.id}/${m.channel}/${m.id}`;
}

function conversationType(c: DiscordChannel): string {
  if (c.kind === "thread" && c.forum) return "forum_post";
  return c.kind === "group" ? "group_dm" : c.kind === "text" ? "channel" : c.kind;
}

/**
 * One observation per channel, thread or DM, from the messages in `fresh` only: the rest of the
 * batch is context the current has already seen.
 */
export function toObservations(batch: DiscordBatch, fresh: Set<DiscordMessage>): Observation[] {
  const out: Observation[] = [];
  const me = batch.self?.id;
  for (const server of batch.servers) {
    const isDMs = server.id === "@me";
    const serverName = isDMs ? "Direct Messages" : server.name ?? "an unnamed server";
    const channels = new Map(server.channels.map((c) => [c.id, c]));
    const names = new Map<string, string>();
    for (const m of server.messages) {
      names.set(m.author, m.authorName);
      for (const u of m.mentions ?? []) names.set(u.id, u.name);
    }
    const nameOf = (id: string) => (id === me ? (batch.self?.name ?? "you") : names.get(id));
    const channelName = (id: string) => channels.get(id)?.name;
    const render = (m: DiscordMessage) => renderText(m, nameOf, channelName);

    const groups = new Map<string, DiscordMessage[]>();
    for (const m of server.messages) {
      if (!fresh.has(m) || !usable(m) || !channels.has(m.channel)) continue;
      groups.set(m.channel, [...(groups.get(m.channel) ?? []), m]);
    }

    for (const [id, messages] of groups) {
      messages.sort((a, b) => compareId(a.id, b.id));
      const conv = channels.get(id)!;
      const fromYou = (m: { author?: string }) => !!me && m.author === me;
      const lines = messages.map((m) => ({
        from: fromYou(m) ? "you" : m.authorName,
        fromYou: fromYou(m),
        at: m.at,
        text: render(m),
        ...(m.replyTo
          ? {
            replyTo: `${
              m.replyTo.author && fromYou(m.replyTo) ? "you" : (m.replyTo.authorName ?? "someone")
            }: ${
              truncate(
                renderText({ text: m.replyTo.text, mentions: [] }, nameOf, channelName),
                140,
              )
            }`,
          }
          : {}),
      })).filter((l) => l.text);
      if (lines.length === 0) continue;
      const last = lines.at(-1)!;

      // A reply pings whoever wrote what it replies to, so it counts as a mention.
      const mentionsYou = !!me &&
        messages.some((m) =>
          m.author !== me && (m.mentions?.some((u) => u.id === me) || m.replyTo?.author === me)
        );
      const isThread = conv.kind === "thread";
      const isPost = isThread && !!conv.forum;
      const youPosted = !!me && server.messages.some((m) => m.channel === id && m.author === me);
      const yourThread = isThread && !!me && (conv.owner === me || youPosted);
      const kind = conv.kind === "direct"
        ? "direct"
        : mentionsYou
        ? "mention"
        : conv.kind === "group"
        ? "group_dm"
        : yourThread && !last.fromYou
        ? "thread_reply"
        : isPost
        ? "forum_post"
        : "channel";

      const dmName = conv.name ?? conv.people?.slice(0, 3).join(", ") ?? "someone";
      const channelLabel = isThread
        ? (conv.parentName ? `#${conv.parentName}` : "a channel")
        : (conv.name ? `#${conv.name}` : "a channel");
      const conversation = isDMs ? dmName : `${channelLabel} in ${serverName}`;

      // A thread's first message: in its parent channel, or quoted by the thread's starter. A forum
      // post's is in the post itself, with the post's id.
      const started = isPost
        ? server.messages.find((m) => m.channel === id && m.id === id)
        : isThread
        ? server.messages.find((m) => m.thread === id) ??
          server.messages.find((m) => m.channel === id && m.type === 21)?.replyTo
        : undefined;
      const startedText = started
        ? renderText({ text: started.text, mentions: [] }, nameOf, channelName)
        : "";
      const startedBy = started && "authorName" in started
        ? (fromYou(started) ? "you" : started.authorName)
        : undefined;

      const actors = new Map<string, IdentityRef>();
      for (const m of messages) {
        if (fromYou(m) || m.bot || actors.has(m.author)) continue;
        actors.set(m.author, { system: "discord", handle: m.author, name: m.authorName });
      }

      const more = lines.length > 1 ? ` (+${lines.length - 1} more)` : "";
      const said = truncate(last.text, 240);
      // A post opened straight from Discord's websocket list has no name anywhere on disk.
      const where = isThread
        ? conv.name
          ? `${isPost ? "Post" : "Thread"} “${conv.name}” in ${conversation}`
          : `${isPost ? "A post" : "A thread"} in ${conversation}`
        : conv.kind === "group"
        ? `Group DM (${dmName})`
        : conversation;
      const summary = conv.kind === "direct"
        ? (last.fromYou ? `You to ${dmName}: ${said}${more}` : `${dmName}: ${said}${more}`)
        : `${where}, ${last.from}: ${said}${more}`;

      out.push({
        sourceRef: `discord:${server.id}/${id}`,
        kind,
        occurredAt: last.at,
        actors: [...actors.values()].slice(0, 50),
        summary: truncate(summary, 1000),
        payload: {
          ...(isDMs ? {} : { server: serverName }),
          conversation,
          conversationType: conversationType(conv),
          ...(conv.priority ? { priority: true } : {}),
          ...(isThread
            ? {
              thread: {
                ...(conv.name ? { name: conv.name } : {}),
                ...(startedBy ? { from: startedBy } : {}),
                ...(started && "at" in started ? { at: started.at } : {}),
                ...(startedText ? { text: truncate(startedText, MAX_TEXT) } : {}),
                ...(isPost ? { forum: true } : {}),
                yours: yourThread,
              },
            }
            : {}),
          newMessages: lines.length,
          lastFromYou: last.fromYou,
          mentionsYou,
          ...(conv.fetchedAt ? { seenAt: conv.fetchedAt } : {}),
          url: permalink(server, messages.at(-1)!),
          messages: lines.slice(-MESSAGES_PER_CHANNEL).map(({ from, at, text, replyTo }) => ({
            from,
            at,
            text: truncate(text, MAX_TEXT),
            ...(replyTo ? { replyTo } : {}),
          })),
        },
      });
    }
  }
  return out;
}
