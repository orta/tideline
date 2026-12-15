// iMessage current, core. Reads Messages' history (iMessage, SMS and RCS) through the app's native
// bridge ("imessage.messages"): the app reads Messages' database and only ever returns the chats
// the user chose in Settings. This core can narrow what it asks for, never widen it, and has no
// network at all.

import type { Ctx, CurrentCore, Cursor, PollResult } from "@tideline/sdk";
import { type IMessage, type IMessageBatch, toObservations } from "./map.ts";

const LOOKBACK_DAYS = 2;
const PAGE = 500;
const MAX_PAGES = 10;

interface IMessageCursor {
  /** The last message row seen. */
  rowid?: number;
  /** The chats chosen at that point; newly chosen ones get the lookback too. */
  chats?: string[];
}

/** Pages through new messages until a short page, or MAX_PAGES. */
async function fetchAll(
  ctx: Ctx,
  params: { afterRowid: number; sinceMs: number; chats?: string[] },
): Promise<{ batch: IMessageBatch; lastRowid: number }> {
  const all: IMessageBatch = { messages: [], chats: [], people: [], chosen: [] };
  let after = params.afterRowid;
  for (let page = 0; page < MAX_PAGES; page++) {
    const b = await ctx.native.call<IMessageBatch>("imessage.messages", {
      ...params,
      afterRowid: after,
      limit: PAGE,
    });
    all.chosen = b.chosen;
    if (b.chosen.length === 0) return { batch: all, lastRowid: after };
    all.messages.push(...b.messages);
    all.chats = b.chats;
    all.people.push(...b.people);
    all.self = b.self;
    if (b.messages.length < PAGE) {
      return { batch: all, lastRowid: Math.max(after, b.maxRowid ?? after) };
    }
    after = b.messages.at(-1)!.rowid;
  }
  return { batch: all, lastRowid: after };
}

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const c = (cursor ?? {}) as IMessageCursor;
    const firstRun = c.rowid === undefined;
    const lookback = Date.now() - LOOKBACK_DAYS * 86_400_000;

    const { batch, lastRowid } = await fetchAll(ctx, {
      afterRowid: c.rowid ?? 0,
      sinceMs: firstRun ? lookback : 0,
    });
    // Nothing chosen yet: keep the cursor as it was, so choosing chats starts with the lookback.
    if (batch.chosen.length === 0) return { observations: [], cursor };

    // Chats chosen since the last poll get their recent history too.
    const known = new Set(c.chats ?? []);
    const added = firstRun ? [] : batch.chosen.filter((id) => !known.has(id));
    if (added.length > 0) {
      const extra = await fetchAll(ctx, { afterRowid: 0, sinceMs: lookback, chats: added });
      // Anything newer than the old cursor is already in the main batch.
      const older = extra.batch.messages.filter((m: IMessage) => m.rowid <= c.rowid!);
      batch.messages.push(...older);
      batch.chats.push(...extra.batch.chats.filter((x) => !batch.chats.some((y) => y.id === x.id)));
      batch.people.push(...extra.batch.people);
    }

    const name = batch.self?.name;
    const self = (batch.self?.handles ?? []).map((handle) => ({
      system: "imessage",
      handle,
      ...(name ? { name } : {}),
    }));
    return {
      observations: toObservations(batch),
      cursor: { rowid: lastRowid, chats: batch.chosen },
      self: self.length > 0 ? self : undefined,
    };
  },
};

export default core;
