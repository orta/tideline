import { assert, assertEquals, assertStringIncludes } from "@std/assert";
import { fromFileUrl } from "@std/path";
import type { Ctx, Logger, Observation } from "@tideline/sdk";
import core from "../currents/jmap/core/index.ts";
import {
  bulkReason,
  type JmapEmail,
  messageText,
  stripQuoted,
  toObservations,
  worthReading,
} from "../currents/jmap/core/map.ts";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { Scheduler } from "../daemon/scheduler.ts";
import { validateObservation } from "../daemon/schemas.ts";
import { FakeBackend } from "../daemon/tide/fake.ts";
import { obs } from "./helpers.ts";
import manifest from "../currents/jmap/manifest.json" with { type: "json" };

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };
const ME = "orta@orta.io";
const INBOX = "mb-inbox";
const SENT = "mb-sent";
const ARCHIVE = "mb-archive";
const HOUR = 3_600_000;

type Stored = JmapEmail & { text?: string; html?: boolean };

let n = 0;
function email(over: Partial<Stored>): Stored {
  n++;
  return {
    id: `M${n}`,
    threadId: `T${n}`,
    mailboxIds: { [INBOX]: true },
    keywords: {},
    from: [{ name: "Sam Jones", email: "Sam@Example.com" }],
    to: [{ name: "Orta", email: ME }],
    cc: null,
    subject: "Lease",
    receivedAt: "2026-12-12T09:00:00Z",
    preview: "preview text",
    ...over,
  };
}

Deno.test("email text: quotes, signatures and Outlook headers are cut; forwards are marked", () => {
  assertEquals(
    stripQuoted(
      "Thanks!\n\nOn Tue, Dec 8, 2026 at 9:00 AM Sam Jones <\nsam@example.com> wrote:\n\n> hi",
    ),
    "Thanks!",
  );
  assertEquals(stripQuoted("Sounds good\r\n> old\r\n> older\r\nsee you"), "Sounds good\nsee you");
  assertEquals(stripQuoted("Done.\n\n-- \nSam Jones\nAcme Inc"), "Done.");
  assertEquals(
    stripQuoted("Sure.\n\nFrom: Sam Jones <sam@x.com>\nSent: Tuesday\nSubject: Re: x\n\nold"),
    "Sure.",
  );
  assertEquals(
    stripQuoted("Can you take this?\n\n---------- Forwarded message ---------\nFrom: a\nlong"),
    "Can you take this?\n\n[forwarded message]",
  );
  // Text that only looks like an attribution stays.
  assertEquals(
    stripQuoted("On Friday I'm away.\nCan you cover?"),
    "On Friday I'm away.\nCan you cover?",
  );
  assertEquals(stripQuoted("From: the team, with thanks"), "From: the team, with thanks");
});

Deno.test("email text: plain parts only, code never kept, HTML-only mail uses the preview", () => {
  const e = email({});
  const body = (value: string, type = "text/plain") => ({
    id: e.id,
    textBody: [{ partId: "1", type }],
    bodyValues: { "1": { value } },
  });
  assertEquals(
    messageText(e, body("Can you run this?\n\n```\nexport KEY=abc\nrm -rf x\n```\n\n> quoted")),
    "Can you run this? [code block, 2 lines]",
  );
  assertEquals(messageText(e, body("<p>Hello</p>", "text/html")), "preview text");
  assertEquals(messageText(e), "preview text");
});

Deno.test("bulk mail is recognised from its headers and sender, and the user's own never is", () => {
  const me = new Set([ME]);
  assertEquals(bulkReason(email({})), null);
  assertEquals(bulkReason(email({ "header:List-Id:asText": "<dev.lists.x>" })), "mailing list");
  assertEquals(
    bulkReason(email({ "header:List-Unsubscribe": "<https://x/unsub>" })),
    "newsletter",
  );
  assertEquals(bulkReason(email({ "header:Precedence:asText": " Bulk " })), "bulk");
  assertEquals(
    bulkReason(email({ "header:Auto-Submitted:asText": "auto-generated" })),
    "automated",
  );
  assertEquals(bulkReason(email({ "header:Auto-Submitted:asText": "no" })), null);
  for (const from of ["noreply@x.com", "no-reply+abc@x.com", "notifications@github.com"]) {
    assertEquals(bulkReason(email({ from: [{ email: from }] })), "no-reply sender", from);
  }
  assertEquals(bulkReason(email({ from: [{ email: "noreen@x.com" }] })), null);

  assertEquals(worthReading(email({ keywords: { $junk: true } }), me), false);
  // The user's own mail is always read, even when it went to a list.
  const mine = email({
    mailboxIds: { [SENT]: true },
    from: [{ email: ME }],
    "header:List-Id:asText": "<x>",
  });
  assertEquals(worthReading(mine, me, SENT), true);
});

Deno.test("one observation per thread: kinds, people and the user's replies", () => {
  n = 0;
  const me = new Set([ME]);
  const sam = email({ threadId: "T-lease", receivedAt: "2026-12-12T09:00:00Z" });
  const reply = email({
    threadId: "T-lease",
    mailboxIds: { [SENT]: true },
    from: [{ name: "Orta", email: ME }],
    to: [{ name: "Sam Jones", email: "sam@example.com" }],
    subject: "Re: Lease",
    receivedAt: "2026-12-12T10:00:00Z",
    keywords: { $seen: true },
  });
  const team = email({
    threadId: "T-team",
    from: [{ name: "Priya", email: "priya@example.com" }],
    to: [{ email: "a@x.com" }, { email: "b@x.com" }],
    cc: [{ email: ME }, { email: "c@x.com" }],
    subject: "RE: Fwd: Offsite plans",
    keywords: { $flagged: true },
  });
  const sentOnly = email({
    threadId: "T-ask",
    mailboxIds: { [SENT]: true },
    from: [{ email: ME }],
    to: [{ name: "Alex", email: "alex@example.com" }],
    subject: "Invoice?",
  });
  // To an address Tideline doesn't know yet (an alias), with nobody else on it: still direct.
  const alias = email({ threadId: "T-alias", to: [{ email: "hello@orta.dev" }], subject: "Hi" });

  const bodies = new Map([[sam.id, {
    id: sam.id,
    textBody: [{ partId: "1", type: "text/plain" }],
    bodyValues: { "1": { value: "Could you sign the renewal by Friday?\n\n-- \nSam" } },
  }]]);
  const out = toObservations([reply, sam, team, sentOnly, alias], bodies, me, SENT);
  for (const o of out) assert(validateObservation(o), JSON.stringify(validateObservation.errors));
  const by = (ref: string) => out.find((o) => o.sourceRef === `jmap:thread/${ref}`)!;

  const lease = by("T-lease");
  assertEquals(lease.kind, "direct");
  assertEquals(lease.occurredAt, "2026-12-12T10:00:00Z");
  assertEquals(lease.actors, [{ system: "email", handle: "sam@example.com", name: "Sam Jones" }]);
  assertEquals(lease.summary, 'You: Lease — "preview text" (+1 more)');
  const p = lease.payload as {
    lastFromYou: boolean;
    messages: { from: string; text: string }[];
  };
  assertEquals(p.lastFromYou, true);
  assertEquals(p.messages.map((m) => m.from), ["Sam Jones", "you"]);
  assertEquals(p.messages[0].text, "Could you sign the renewal by Friday?");

  const t = by("T-team");
  assertEquals(t.kind, "cc");
  assertEquals((t.payload as { subject: string }).subject, "Offsite plans");
  assertEquals((t.payload as { otherRecipients: number }).otherRecipients, 3);
  assertEquals((t.payload as { flagged?: boolean }).flagged, true);

  assertEquals(by("T-ask").kind, "sent");
  assertEquals(by("T-ask").actors, []);
  assertStringIncludes(by("T-ask").summary, "You to Alex: Invoice?");
  assertEquals(by("T-alias").kind, "direct");
});

/**
 * A JMAP server in memory, enough of RFC 8621 for this current. It records every method called,
 * so the test can check the current only ever reads.
 */
function fakeJmap(emails: Stored[], opts: { submission?: boolean; apiHost?: string } = {}) {
  const apiUrl = `https://${opts.apiHost ?? "phl.api.fastmail.com"}/jmap/api/`;
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const caps: Record<string, unknown> = {
    "urn:ietf:params:jmap:core": {},
    "urn:ietf:params:jmap:mail": {},
    ...(opts.submission ? { "urn:ietf:params:jmap:submission": {} } : {}),
  };
  const matches = (e: Stored, f: Record<string, unknown>): boolean => {
    if (f.operator === "OR") {
      return (f.conditions as Record<string, unknown>[]).some((c) => matches(e, c));
    }
    if (f.inMailbox && !e.mailboxIds[f.inMailbox as string]) return false;
    if (f.after && !(Date.parse(e.receivedAt) > Date.parse(f.after as string))) return false;
    return true;
  };
  const project = (e: Stored, props: string[], args: Record<string, unknown>) => {
    const out: Record<string, unknown> = {};
    for (const p of props) {
      if (p === "textBody") {
        out.textBody = [{ partId: "1", type: e.html ? "text/html" : "text/plain" }];
      } else if (p === "bodyValues") {
        if (args.fetchTextBodyValues) out.bodyValues = { "1": { value: e.text ?? "" } };
      } else out[p] = (e as Record<string, unknown>)[p] ?? null;
    }
    return out;
  };

  const fetch = (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url = String(input instanceof Request ? input.url : input);
    // What the sandbox does: only the manifest's hosts.
    const host = new URL(url).host;
    if (!manifest.net.includes(host)) {
      throw new Error(`Requires net access to "${host}:443", run again with the --allow-net flag`);
    }
    if ((init?.headers as Record<string, string>)?.Authorization !== "Bearer tok") {
      return Promise.resolve(new Response("no", { status: 401 }));
    }
    if (url === "https://api.fastmail.com/jmap/session") {
      return Promise.resolve(Response.json({
        apiUrl,
        username: "orta@fastmail.com",
        capabilities: caps,
        primaryAccounts: { "urn:ietf:params:jmap:mail": "u1" },
        accounts: { u1: { accountCapabilities: caps } },
      }));
    }
    assertEquals(url, apiUrl);
    const req = JSON.parse(String(init?.body)) as {
      using: string[];
      methodCalls: [string, Record<string, unknown>, string][];
    };
    const results = new Map<string, Record<string, unknown>>();
    const methodResponses = req.methodCalls.map(([name, args, tag]) => {
      calls.push({ name, args });
      let res: Record<string, unknown>;
      if (name === "Mailbox/get") {
        res = {
          list: [
            { id: INBOX, name: "Inbox", role: "inbox" },
            { id: SENT, name: "Sent", role: "sent" },
            { id: ARCHIVE, name: "Archive", role: "archive" },
          ],
        };
      } else if (name === "Identity/get") {
        assert(req.using.includes("urn:ietf:params:jmap:submission"));
        res = { list: [{ email: "Orta@Orta.io" }] };
      } else if (name === "Email/query") {
        const all = emails.filter((e) => matches(e, args.filter as Record<string, unknown>))
          .sort((a, b) => a.receivedAt.localeCompare(b.receivedAt));
        const pos = (args.position as number) ?? 0;
        res = { ids: all.slice(pos, pos + (args.limit as number)).map((e) => e.id) };
      } else if (name === "Email/get") {
        // As Fastmail does: RFC 2369's List-* headers (List-Id aside) have no Text form.
        const bad = (args.properties as string[] | undefined ?? []).find((p) =>
          /^header:List-(Help|Unsubscribe|Subscribe|Post|Owner|Archive):asText$/i.test(p)
        );
        if (bad) {
          return ["error", { type: "invalidArguments", arguments: [`properties[${bad}]`] }, tag];
        }
        const ref = args["#ids"] as { resultOf: string } | undefined;
        const ids = ref ? results.get(ref.resultOf)!.ids as string[] : args.ids as string[];
        res = {
          list: ids.map((id) => emails.find((e) => e.id === id)!)
            .map((e) => project(e, args.properties as string[], args)),
        };
      } else {
        return ["error", { type: "unknownMethod" }, tag];
      }
      results.set(tag, res);
      return [name, res, tag];
    });
    return Promise.resolve(Response.json({ methodResponses }));
  };
  return { fetch, calls };
}

async function withFetch<T>(f: typeof fetch, run: () => Promise<T>): Promise<T> {
  const real = globalThis.fetch;
  globalThis.fetch = f as typeof fetch;
  try {
    return await run();
  } finally {
    globalThis.fetch = real;
  }
}

const ctx = (token = "tok"): Ctx => ({
  native: { capabilities: () => Promise.resolve([]), call: () => Promise.reject(new Error("no")) },
  secrets: { get: () => Promise.resolve(token) },
  log: silent,
});

Deno.test("polling reads the inbox and Sent, drops bulk mail unread, and never writes", async () => {
  n = 0;
  const now = Date.now();
  const at = (hoursAgo: number) =>
    new Date(Math.floor((now - hoursAgo * HOUR) / 1000) * 1000).toISOString().replace(".000", "");
  const emails: Stored[] = [
    email({ threadId: "T-lease", receivedAt: at(3), text: "Could you sign by Friday?" }),
    email({
      threadId: "T-lease",
      mailboxIds: { [SENT]: true },
      from: [{ email: ME }],
      to: [{ email: "sam@example.com" }],
      receivedAt: at(2),
      text: "Signed, thanks!\n\nOn Tue, Sam wrote:\n> Could you sign",
    }),
    email({ threadId: "T-old", receivedAt: at(24 * 5), text: "before the lookback" }),
    email({ threadId: "T-filed", mailboxIds: { [ARCHIVE]: true }, receivedAt: at(1) }),
    // Enough newsletters to need a second page.
    ...Array.from({ length: 140 }, (_, i) =>
      email({
        from: [{ name: "Weekly", email: "news@letters.example" }],
        "header:List-Unsubscribe": "<https://unsub>",
        receivedAt: at(20 - i * 0.1),
      })),
  ];
  const server = fakeJmap(emails);

  const first = await withFetch(server.fetch, () => core.poll(ctx(), null));
  assertEquals(first.observations.map((o: Observation) => o.sourceRef), ["jmap:thread/T-lease"]);
  const lease = first.observations[0];
  assertEquals(lease.kind, "direct");
  assertEquals(
    (lease.payload as { messages: { text: string }[] }).messages.map((m) => m.text),
    ["Could you sign by Friday?", "Signed, thanks!"],
  );
  // Two pages of query; bodies only for the two messages worth reading.
  assertEquals(server.calls.filter((c) => c.name === "Email/query").length, 2);
  const bodyGets = server.calls.filter((c) => c.name === "Email/get" && c.args.fetchTextBodyValues);
  assertEquals(bodyGets.flatMap((c) => c.args.ids as string[]), ["M1", "M2"]);
  // Read-only: nothing but queries and gets, and no Identity/get without the submission scope.
  assertEquals(
    [...new Set(server.calls.map((c) => c.name))].sort(),
    ["Email/get", "Email/query", "Mailbox/get"],
  );
  // The user's addresses: the login, and what their Sent mail came from.
  assertEquals(first.self?.map((s) => s.handle).sort(), ["orta@fastmail.com", ME]);
  // The newest mail read is the reply, two hours ago; the next poll starts a minute before it.
  const cursor = first.cursor as { since: string; seen: string[] };
  assertEquals(
    cursor.since,
    new Date(Date.parse(at(2)) - 60_000).toISOString().replace(".000", ""),
  );
  assertEquals(cursor.seen, ["M2"]);

  // Nothing new: the overlap re-reads the reply, which doesn't come back as a thread of its own.
  const second = await withFetch(server.fetch, () => core.poll(ctx(), first.cursor));
  assertEquals(second.observations, []);
  assertEquals((second.cursor as { since: string }).since, cursor.since);

  // A new message in the thread comes through on its own.
  emails.push(email({ threadId: "T-lease", receivedAt: at(0.5), text: "Got it, thanks" }));
  const later = await withFetch(server.fetch, () => core.poll(ctx(), second.cursor));
  assertEquals(
    later.observations.map((o) => (o.payload as { messages: unknown[] }).messages.length),
    [1],
  );

  // With the submission scope, identities are asked for too.
  const full = fakeJmap(emails, { submission: true });
  const third = await withFetch(full.fetch, () => core.poll(ctx(), null));
  assert(full.calls.some((c) => c.name === "Identity/get"));
  assertEquals(third.self?.map((s) => s.handle).sort(), ["orta@fastmail.com", ME]);

  // A bad token says so plainly.
  let error = "";
  await withFetch(server.fetch, () => core.poll(ctx("nope"), null)).catch((e) => error = e.message);
  assertEquals(error, "Fastmail rejected the token (401). Set a new one.");

  // An account whose API is on a host the manifest doesn't list says which one to approve.
  const moved = fakeJmap(emails, { apiHost: "sea.api.fastmail.com" });
  await withFetch(moved.fetch, () => core.poll(ctx(), null)).catch((e) => error = e.message);
  assertStringIncludes(error, "from sea.api.fastmail.com,");
  assertStringIncludes(error, "tideline currents approve jmap");
});

Deno.test("email is installed as an optional, low-priority current", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-jmap-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  await installBundled(app.paths, fromFileUrl(new URL("../currents/", import.meta.url)));
  const cur = (await app.currents()).find((c) => c.id === "jmap")!;
  assertEquals(cur.manifest.priority, "low");
  assertEquals(cur.manifest.urgentKinds, []);
  assertEquals(await app.missingSecrets(cur), ["token"]);

  // Without a token the scheduler leaves it alone: no poll, so no error against it.
  await new Scheduler(app, undefined, new FakeBackend()).tick();
  assertEquals(app.store.getCursor("jmap"), null);

  // A tide takes other currents' observations first; email fills what room is left.
  await app.store.insertObservations("jmap", [
    obs({ sourceRef: "jmap:thread/T1", kind: "direct", occurredAt: "2026-12-01T09:00:00Z" }),
  ], app.machine);
  await app.store.insertObservations(
    "github",
    [obs({ occurredAt: "2026-12-10T09:00:00Z" })],
    app.machine,
  );
  app.config.tide.maxObservations = 1;
  const outcome = await app.tide({ backend: new FakeBackend() });
  assertEquals(outcome?.observations, 1);
  assertEquals(app.store.untidedObservations(10).map((o) => o.currentId), ["jmap"]);
  app.close();
});
