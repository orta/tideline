// Email current, core. Reads new mail over JMAP (RFC 8620/8621) from Fastmail, using a read-only
// API token: the inbox for what arrives, and Sent for the user's own replies. Mailing lists,
// newsletters and automated mail are dropped here, before anything is stored, so they never cost a
// tide. Read-only: Email/query and Email/get change nothing, not even a message's $seen keyword.
//
// The session lives on api.fastmail.com, but it names a regional host for each account's API
// (phl.api.fastmail.com). Every host must be in the manifest, which the user approves; so must
// another JMAP provider's, along with its session URL here.

import type { Ctx, CurrentCore, Cursor, PollResult } from "@tideline/sdk";
import {
  addressOf,
  EMAIL_PROPERTIES,
  type JmapBody,
  type JmapEmail,
  toObservations,
  worthReading,
} from "./map.ts";

export const SESSION_URL = "https://api.fastmail.com/jmap/session";
const CORE = "urn:ietf:params:jmap:core";
const MAIL = "urn:ietf:params:jmap:mail";
const SUBMISSION = "urn:ietf:params:jmap:submission";

const FIRST_RUN_LOOKBACK_DAYS = 2;
const PAGE = 100;
const MAX_PAGES = 5;
const BODY_BATCH = 50;
const MAX_BODY_BYTES = 4000;
const MAX_SELF = 20;
/** Re-read a little before the newest mail seen, in case mail arrives out of order. */
const OVERLAP_MS = 60_000;
const MAX_SEEN = 500;

interface JmapCursor {
  /** receivedAt to read from next time. */
  since?: string;
  /**
   * Mail already read from after `since`. The overlap reads it again, and without this a thread
   * would come back as a second, partial observation the daemon can't recognise as a repeat.
   */
  seen?: string[];
  /** The user's addresses: from Identity/get when the token allows it, and from their Sent mail. */
  me?: string[];
}

interface Session {
  apiUrl: string;
  username?: string;
  capabilities: Record<string, unknown>;
  primaryAccounts: Record<string, string>;
  accounts: Record<string, { accountCapabilities?: Record<string, unknown> }>;
}

type Invocation = [string, Record<string, unknown>, string];

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const c = (cursor ?? {}) as JmapCursor;
    const token = await ctx.secrets.get("token");
    const session = await getSession(token);
    const accountId = session.primaryAccounts[MAIL];
    if (!accountId) throw new Error("This JMAP account has no mail; does the token cover email?");
    const jmap = client(session.apiUrl, token);

    // Identity/get needs the submission capability, which a read-only token may not carry.
    const canSubmit = SUBMISSION in session.capabilities &&
      SUBMISSION in (session.accounts[accountId]?.accountCapabilities ?? {});
    const first = await jmap(canSubmit ? [CORE, MAIL, SUBMISSION] : [CORE, MAIL], [
      ["Mailbox/get", { accountId, ids: null, properties: ["id", "name", "role"] }, "m"],
      ...(canSubmit
        ? [["Identity/get", { accountId, properties: ["email"] }, "i"] as Invocation]
        : []),
    ]);
    const mailboxes = result<{ list: { id: string; role?: string | null }[] }>(
      first,
      "m",
      "Mailbox/get",
    ).list;
    const inbox = mailboxes.find((m) => m.role === "inbox")?.id;
    const sent = mailboxes.find((m) => m.role === "sent")?.id;
    if (!inbox) throw new Error("No inbox found in this JMAP account");
    const identities = canSubmit
      ? (optionalResult<{ list: { email?: string }[] }>(first, "i", "Identity/get")?.list ?? [])
      : [];

    const me = new Set(
      [...(c.me ?? []), ...identities.map((i) => i.email), session.username]
        .map((a) => addressOf({ email: a })).filter((a): a is string => !!a),
    );

    const since = c.since ?? jmapDate(Date.now() - FIRST_RUN_LOOKBACK_DAYS * 86_400_000);
    const filter = sent
      ? {
        operator: "OR",
        conditions: [{ inMailbox: inbox, after: since }, { inMailbox: sent, after: since }],
      }
      : { inMailbox: inbox, after: since };

    // Oldest first, so a backlog is read in order across polls rather than skipped.
    const fetched: JmapEmail[] = [];
    let full = false;
    for (let page = 0; page < MAX_PAGES; page++) {
      const res = await jmap([CORE, MAIL], [
        ["Email/query", {
          accountId,
          filter,
          sort: [{ property: "receivedAt", isAscending: true }],
          position: page * PAGE,
          limit: PAGE,
        }, "q"],
        ["Email/get", {
          accountId,
          "#ids": { resultOf: "q", name: "Email/query", path: "/ids" },
          properties: EMAIL_PROPERTIES,
        }, "g"],
      ]);
      const ids = result<{ ids: string[] }>(res, "q", "Email/query").ids;
      fetched.push(...result<{ list: JmapEmail[] }>(res, "g", "Email/get").list);
      full = ids.length === PAGE;
      if (!full) break;
    }
    if (full) ctx.log.info(`more than ${PAGE * MAX_PAGES} new emails; the rest come next poll`);
    const seen = new Set(c.seen ?? []);
    const emails = fetched.filter((e) => !seen.has(e.id));

    // The user's own Sent mail says which addresses are theirs, aliases included.
    for (const e of emails) {
      const from = addressOf(e.from?.[0]);
      if (from && sent && e.mailboxIds[sent]) me.add(from);
    }

    const keep = emails.filter((e) => worthReading(e, me, sent));
    const bodies = new Map<string, JmapBody>();
    for (let i = 0; i < keep.length; i += BODY_BATCH) {
      const res = await jmap([CORE, MAIL], [
        ["Email/get", {
          accountId,
          ids: keep.slice(i, i + BODY_BATCH).map((e) => e.id),
          properties: ["id", "textBody", "bodyValues"],
          fetchTextBodyValues: true,
          maxBodyValueBytes: MAX_BODY_BYTES,
        }, "b"],
      ]);
      for (const b of result<{ list: JmapBody[] }>(res, "b", "Email/get").list) bodies.set(b.id, b);
    }
    const skipped = emails.length - keep.length;
    if (skipped > 0) ctx.log.debug(`left out ${skipped} lists, newsletters and automated mail`);

    const newest = fetched.map((e) => e.receivedAt).sort().at(-1);
    const nextSince = newest
      ? jmapDate(Math.max(Date.parse(since), Date.parse(newest) - OVERLAP_MS))
      : since;
    const nextSeen = fetched.filter((e) => Date.parse(e.receivedAt) > Date.parse(nextSince))
      .map((e) => e.id).slice(-MAX_SEEN);
    const mine = [...me].slice(0, MAX_SELF);
    return {
      observations: toObservations(keep, bodies, me, sent),
      cursor: { since: nextSince, seen: nextSeen, me: mine },
      self: mine.map((handle) => ({ system: "email", handle })),
    };
  },
};

export default core;

/** RFC 8620 UTCDate: no fractional seconds when they're zero, so leave them out. */
export function jmapDate(ms: number): string {
  return new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(/\.000Z$/, "Z");
}

async function getSession(token: string): Promise<Session> {
  const res = await fetch(SESSION_URL, {
    headers: { Authorization: `Bearer ${token}`, Accept: "application/json" },
  });
  await check(res, "session");
  const session = await res.json() as Session;
  if (typeof session?.apiUrl !== "string" || !session.primaryAccounts) {
    throw new Error("The JMAP session response is missing apiUrl or primaryAccounts");
  }
  return session;
}

type MethodResponses = [string, Record<string, unknown>, string][];

function client(apiUrl: string, token: string) {
  return async (using: string[], methodCalls: Invocation[]): Promise<MethodResponses> => {
    let res: Response;
    try {
      res = await fetch(apiUrl, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify({ using, methodCalls }),
      });
    } catch (e) {
      // The sandbox only reaches the manifest's hosts, and Fastmail may move an account's API.
      if (!/Requires net access/.test(String(e))) throw e;
      throw new Error(
        `Fastmail serves this account's API from ${new URL(apiUrl).host}, which the Email ` +
          `current isn't allowed to reach. Add it to "net" in currents/jmap/manifest.json, then ` +
          `run: tideline currents approve jmap`,
      );
    }
    await check(res, "API");
    const json = await res.json() as { methodResponses?: MethodResponses };
    if (!Array.isArray(json.methodResponses)) {
      throw new Error("The JMAP API answered without methodResponses");
    }
    return json.methodResponses;
  };
}

function optionalResult<T>(res: MethodResponses, tag: string, name: string): T | null {
  const r = res.find(([, , t]) => t === tag);
  return r && r[0] === name ? r[1] as T : null;
}

function result<T>(res: MethodResponses, tag: string, name: string): T {
  const r = res.find(([, , t]) => t === tag);
  if (!r) throw new Error(`JMAP ${name}: no response`);
  if (r[0] === "error") {
    const { type, description, arguments: args } = r[1] as {
      type?: string;
      description?: string;
      arguments?: string[];
    };
    // Fastmail names the offending arguments, e.g. "properties[11:header:X:asText]".
    const detail = description ?? (Array.isArray(args) ? args.join(", ") : "");
    throw new Error(`JMAP ${name} failed: ${type ?? "error"}${detail ? ` (${detail})` : ""}`);
  }
  return r[1] as T;
}

async function check(res: Response, what: string): Promise<void> {
  if (res.ok) return;
  const body = await res.text().catch(() => "");
  if (res.status === 401 || res.status === 403) {
    throw new Error(`Fastmail rejected the token (${res.status}). Set a new one.`);
  }
  if (res.status === 429) throw new Error("Fastmail is rate limiting; trying again next poll");
  throw new Error(`JMAP ${what} request failed: ${res.status} ${body.slice(0, 200)}`);
}
