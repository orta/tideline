// Git current, core. Reads the user's pushes through the daemon's "git.pushes" capability, from
// repositories in the folders chosen in Settings (or `tideline git add <folder>`). No network.
// Pushes are how Tideline learns something is finished: the tide matches them to open items.

import type { Ctx, CurrentCore, Cursor, PollResult } from "@tideline/sdk";
import { type GitPushes, pushKey, selfIdentity, toObservations } from "./map.ts";

/** How far back the first poll looks, so pushes from the last day or two can close items. */
const LOOKBACK_DAYS = 2;
/** Pushes can be logged a moment out of order across repositories; look back a little further. */
const OVERLAP_MS = 5 * 60_000;
const LIMIT = 100;

interface GitCursor {
  /** The newest push handled, ms. */
  since?: number;
  /** Pushes handled since `since` minus the overlap. */
  seen?: string[];
}

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const prev = (cursor ?? {}) as GitCursor;
    const now = Date.now();
    const since = typeof prev.since === "number"
      ? prev.since - OVERLAP_MS
      : now - LOOKBACK_DAYS * 86_400_000;
    const batch = await ctx.native.call<GitPushes>("git.pushes", { sinceMs: since, limit: LIMIT });
    // No folders yet: keep the cursor, so the first folder chosen starts with the lookback.
    if (batch.folders.length === 0) return { observations: [], cursor };

    const seen = new Set(prev.seen ?? []);
    const fresh = batch.pushes.filter((p) => !seen.has(pushKey(p)));
    const newest = Math.max(prev.since ?? 0, ...batch.pushes.map((p) => p.at));
    const keep = [...seen, ...fresh.map(pushKey)].filter((k) => {
      const at = Number(k.split("|").at(-1));
      return at >= newest - OVERLAP_MS;
    });
    const me = selfIdentity(batch.self);
    return {
      observations: toObservations(batch, fresh),
      cursor: { since: newest > 0 ? newest : now - LOOKBACK_DAYS * 86_400_000, seen: keep },
      self: me ? [me] : undefined,
    };
  },
};

export default core;
