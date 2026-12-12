// Slack current, core. Reads Slack Desktop's local cache through the app's native bridge
// ("slack.messages"). The app decides which workspaces may be read (Settings); ext/channels.json
// decides which conversations in them this current asks for. No network at all.

import type { Ctx, CurrentCore, Cursor, IdentityRef, PollResult } from "@tideline/sdk";
import { readChannelsFile, toWant } from "./config.ts";
import {
  compareTs,
  groupKey,
  type SlackBatch,
  type SlackMessage,
  toObservations,
  tsFromMs,
} from "./map.ts";

const LOOKBACK_DAYS = 2;
const LIMIT = 3000;
/** Keeps the cursor well under the host's 64KB limit. */
const MAX_SEEN = 800;
const CHANNELS_FILE = new URL("../ext/channels.json", import.meta.url);

interface SlackCursor {
  /** Per conversation, and per thread ("C123/1700000000.000100"): the newest message handled. */
  seen?: Record<string, string>;
}

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const want = toWant(await readChannelsFile(CHANNELS_FILE));
    // Nothing chosen: keep the cursor, so whatever is chosen later starts with the lookback.
    if (Object.keys(want).length === 0) return { observations: [], cursor };

    const floor = tsFromMs(Date.now() - LOOKBACK_DAYS * 86_400_000);
    const batch = await ctx.native.call<SlackBatch>("slack.messages", {
      want,
      sinceTs: floor,
      limit: LIMIT,
    });
    if (batch.chosen.length === 0) return { observations: [], cursor };
    for (const ws of batch.workspaces) {
      if (ws.unresolved?.length) {
        ctx.log.warn(`${ws.name}: no conversation matches ${ws.unresolved.join(", ")}`);
      }
    }
    for (const key of batch.skipped ?? []) {
      ctx.log.info(
        `${key} is in ext/channels.json but isn't turned on in Settings, or isn't cached`,
      );
    }

    // New: newer than the last message handled in its conversation or thread. A conversation or
    // thread with nothing handled yet starts at the lookback, which the bridge already applied.
    const seen = { ...((cursor as SlackCursor | null)?.seen ?? {}) };
    const fresh = new Set<SlackMessage>();
    for (const ws of batch.workspaces) {
      for (const m of ws.messages) {
        const last = seen[groupKey(m)];
        if (!last || compareTs(m.ts, last) > 0) fresh.add(m);
      }
    }
    const observations = toObservations(batch, fresh);

    for (const ws of batch.workspaces) {
      for (const m of ws.messages) {
        const key = groupKey(m);
        if (!seen[key] || compareTs(m.ts, seen[key]) > 0) seen[key] = m.ts;
      }
    }
    // Nothing older than the lookback comes back, so older marks can go.
    const kept = Object.entries(seen)
      .filter(([, ts]) => compareTs(ts, floor) >= 0)
      .sort((a, b) => compareTs(b[1], a[1]))
      .slice(0, MAX_SEEN);

    const self: IdentityRef[] = batch.workspaces.flatMap((ws) =>
      ws.self?.id
        ? [{ system: "slack", handle: ws.self.id, ...(ws.self.name ? { name: ws.self.name } : {}) }]
        : []
    );
    return {
      observations,
      cursor: { seen: Object.fromEntries(kept) },
      self: self.length > 0 ? self : undefined,
    };
  },
};

export default core;
