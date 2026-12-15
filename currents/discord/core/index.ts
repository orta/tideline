// Discord current, core. Reads Discord Desktop's local cache through the app's native bridge
// ("discord.messages"). The app decides which servers may be read (Settings); ext/channels.json
// decides which channels in them this current asks for. No network at all.

import type { Ctx, CurrentCore, Cursor, PollResult } from "@tideline/sdk";
import { readChannelsFile, toWant } from "./config.ts";
import {
  compareId,
  type DiscordBatch,
  type DiscordMessage,
  idFromMs,
  toObservations,
} from "./map.ts";

/**
 * Longer than Slack's: Discord caches a channel's messages only when the user opens it, so they
 * can turn up days after they were sent.
 */
const LOOKBACK_DAYS = 3;
const LIMIT = 3000;
/** Keeps the cursor well under the host's 64KB limit. */
const MAX_SEEN = 800;
const CHANNELS_FILE = new URL("../ext/channels.json", import.meta.url);

interface DiscordCursor {
  /** Per channel, thread or DM: the newest message handled. */
  seen?: Record<string, string>;
}

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const want = toWant(await readChannelsFile(CHANNELS_FILE));
    // Nothing chosen: keep the cursor, so whatever is chosen later starts with the lookback.
    if (Object.keys(want).length === 0) return { observations: [], cursor };

    const sinceMs = Date.now() - LOOKBACK_DAYS * 86_400_000;
    const floor = idFromMs(sinceMs);
    const batch = await ctx.native.call<DiscordBatch>("discord.messages", {
      want,
      sinceMs,
      limit: LIMIT,
    });
    if (batch.chosen.length === 0) return { observations: [], cursor };
    for (const server of batch.servers) {
      if (server.unresolved?.length) {
        ctx.log.warn(
          `${server.name ?? server.id}: no channel matches ${server.unresolved.join(", ")}`,
        );
      }
    }
    for (const key of batch.skipped ?? []) {
      ctx.log.info(
        `${key} is in ext/channels.json but isn't turned on in Settings, or has nothing cached`,
      );
    }

    // New: newer than the last message handled in its channel. A channel with nothing handled yet
    // starts at the lookback, which the bridge already applied.
    const seen = { ...((cursor as DiscordCursor | null)?.seen ?? {}) };
    const fresh = new Set<DiscordMessage>();
    for (const server of batch.servers) {
      for (const m of server.messages) {
        const last = seen[m.channel];
        if (!last || compareId(m.id, last) > 0) fresh.add(m);
      }
    }
    const observations = toObservations(batch, fresh);

    for (const server of batch.servers) {
      for (const m of server.messages) {
        if (!seen[m.channel] || compareId(m.id, seen[m.channel]) > 0) seen[m.channel] = m.id;
      }
    }
    // Nothing older than the lookback comes back, so older marks can go.
    const kept = Object.entries(seen)
      .filter(([, id]) => compareId(id, floor) >= 0)
      .sort((a, b) => compareId(b[1], a[1]))
      .slice(0, MAX_SEEN);

    const me = batch.self;
    return {
      observations,
      cursor: { seen: Object.fromEntries(kept) },
      self: me?.id
        ? [{ system: "discord", handle: me.id, ...(me.name ? { name: me.name } : {}) }]
        : undefined,
    };
  },
};

export default core;
