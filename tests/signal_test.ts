import { assert, assertEquals, assertStringIncludes } from "@std/assert";
import { fromFileUrl } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import {
  renderText,
  type SignalBatch,
  type SignalMessage,
  toObservations,
} from "../currents/signal/core/map.ts";

const ME = "aci-me";
const SAM = "aci-sam";
const PRIYA = "aci-priya";
const T0 = Date.UTC(2026, 11, 12, 9, 0, 0);

let row = 0;
function msg(over: Partial<SignalMessage>): SignalMessage {
  row++;
  return {
    rowid: row,
    id: `m${row}`,
    conversationId: "chat-sam",
    type: "incoming",
    sentAt: T0 + row * 60_000,
    sender: SAM,
    body: "hi",
    bodyRanges: [],
    attachments: 0,
    expireTimer: 0,
    isViewOnce: false,
    isStory: false,
    deleted: false,
    ...over,
  };
}

function batch(messages: SignalMessage[]): SignalBatch {
  return {
    messages,
    chats: [
      { id: "chat-sam", type: "private", name: "Sam Jones", serviceId: SAM },
      { id: "chat-family", type: "group", name: "Family" },
      { id: "chat-me", type: "note_to_self", name: "Note to Self", serviceId: ME },
    ],
    people: [{ id: "c-priya", type: "private", name: "Priya", serviceId: PRIYA }],
    self: { serviceId: ME, name: "Orta" },
    maxRowid: row,
    chosen: ["chat-sam", "chat-family", "chat-me"],
  };
}

const names = (id: string) => ({ [SAM]: "Sam Jones", [ME]: "Orta" } as Record<string, string>)[id];

Deno.test("Signal text: mentions get names, code and spoilers stay out", () => {
  const body = "￼ can you run deploy.sh --prod and check the plot twist? ```\nexport X=1\n```";
  const at = (s: string) => ({ start: body.indexOf(s), length: s.length });
  const text = renderText(
    msg({
      body,
      bodyRanges: [
        { start: 0, length: 1, mention: ME },
        { ...at("deploy.sh --prod"), style: 5 }, // monospace
        { ...at("plot twist"), style: 3 }, // spoiler
        { ...at("you"), style: 1 }, // bold: kept as it is
      ],
    }),
    names,
  );
  assertEquals(text, "@Orta can you run [code] and check the [spoiler]? [code block]");
  assertEquals(renderText(msg({ body: "", attachments: 2 }), names), "[2 attachments]");
  assertEquals(renderText(msg({ body: "look", attachments: 1 }), names), "look [attachment]");
});

Deno.test("Signal: one observation per chat, ephemeral messages never kept", () => {
  row = 0;
  const obs = toObservations(batch([
    msg({ body: "Can you send me the invoice by Friday?" }),
    msg({ type: "outgoing", sender: ME, body: "Yes, tonight" }),
    msg({ body: "this one disappears", expireTimer: 3600 }),
    msg({ body: "view once", isViewOnce: true }),
    msg({ body: "deleted", deleted: true }),
    msg({ body: "a story reply", isStory: true }),
    msg({ type: "keychange", body: undefined }),
    msg({ conversationId: "chat-family", sender: PRIYA, body: "Dinner at 7?" }),
    msg({
      conversationId: "chat-family",
      sender: PRIYA,
      body: "￼ are you bringing dessert?",
      bodyRanges: [{ start: 0, length: 1, mention: ME }],
    }),
    msg({ conversationId: "chat-me", type: "outgoing", sender: ME, body: "renew passport" }),
    msg({ conversationId: "chat-unchosen", body: "never asked for" }),
  ]));

  assertEquals(obs.map((o) => [o.sourceRef, o.kind]), [
    ["signal:chat/chat-sam", "direct"],
    ["signal:chat/chat-family", "mention"],
    ["signal:chat/chat-me", "note_to_self"],
  ]);
  const all = JSON.stringify(obs);
  for (const gone of ["disappears", "view once", "deleted", "story reply", "never asked"]) {
    assertEquals(all.includes(gone), false, gone);
  }

  const [sam, family, note] = obs;
  assertEquals(sam.summary, "You to Sam Jones: Yes, tonight (+1 more)");
  assertEquals(sam.actors, [{ system: "signal", handle: SAM, name: "Sam Jones" }]);
  const p = sam.payload as { lastFromYou: boolean; messages: { from: string; text: string }[] };
  assertEquals(p.lastFromYou, true);
  assertEquals(p.messages.map((m) => `${m.from}: ${m.text}`), [
    "Sam Jones: Can you send me the invoice by Friday?",
    "you: Yes, tonight",
  ]);

  assertEquals(family.summary, "Family, Priya: @Orta are you bringing dessert? (+1 more)");
  assertEquals(family.actors, [{ system: "signal", handle: PRIYA, name: "Priya" }]);
  assertEquals(note.summary, "Note to self: renew passport");
  assertEquals(note.actors, []);
});

Deno.test("Signal: a starred chat is flagged to the tide", () => {
  row = 0;
  const b = batch([
    msg({ body: "Can you pick up the kids at 4?" }),
    msg({ conversationId: "chat-family", sender: PRIYA }),
  ]);
  b.chats[0].priority = true;
  const [sam, family] = toObservations(b);
  assertEquals((sam.payload as { priority?: boolean }).priority, true);
  assertEquals("priority" in (family.payload as object), false);
});

Deno.test("Signal: Signal's own mentionsMe flag counts, replies to you count", () => {
  row = 0;
  const obs = toObservations(batch([
    msg({ conversationId: "chat-family", sender: PRIYA, body: "@you", mentionsMe: true }),
  ]));
  assertEquals(obs[0].kind, "mention");
  const replies = toObservations(batch([
    msg({ conversationId: "chat-family", sender: PRIYA, body: "agreed", quoteAuthor: ME }),
  ]));
  assertEquals(replies[0].kind, "mention");
  const chatter = toObservations(batch([
    msg({ conversationId: "chat-family", sender: PRIYA, body: "agreed", quoteAuthor: SAM }),
  ]));
  assertEquals(chatter[0].kind, "group");
});

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

Deno.test("the Signal current runs sandboxed and only asks the bridge, narrowing as chats are added", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-signal-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  const bundled = fromFileUrl(new URL("../currents/", import.meta.url));
  await installBundled(app.paths, bundled);
  const cur = (await app.currents()).find((c) => c.id === "signal")!;

  // Without the app there's no bridge: unavailable, not an error.
  assertEquals(await app.host.missingCapabilities(cur), ["signal.messages"]);

  row = 0;
  let chosen: string[] = [];
  const calls: Record<string, unknown>[] = [];
  const store = [
    msg({ rowid: 1, body: "old, before the first poll", sentAt: Date.now() - 5 * 86_400_000 }),
    msg({ rowid: 2, body: "Can you call me?", sentAt: Date.now() - 3_600_000 }),
    msg({
      rowid: 3,
      conversationId: "chat-family",
      sender: PRIYA,
      body: "Lunch Sunday?",
      sentAt: Date.now() - 1_800_000,
    }),
  ];
  app.bridge.capabilities = () => Promise.resolve(["notify", "signal.messages"]);
  app.bridge.call = <T>(method: string, params?: unknown) => {
    assertEquals(method, "signal.messages");
    const p = params as { afterRowid: number; sinceMs: number; limit: number; chats?: string[] };
    calls.push(p);
    // What the app does: only chosen chats, narrowed by the current's request.
    const chats = p.chats ? chosen.filter((c) => p.chats!.includes(c)) : chosen;
    const b = batch(
      store.filter((m) =>
        m.rowid > p.afterRowid && m.sentAt! >= p.sinceMs && chats.includes(m.conversationId)
      ),
    );
    b.chats = b.chats.filter((c) => chats.includes(c.id));
    b.chosen = chosen;
    b.maxRowid = store.length;
    return Promise.resolve(b as T);
  };

  // Nothing chosen: no observations, and the cursor stays unset so choosing starts with history.
  assertEquals((await app.poll(cur)).inserted, 0);
  assertEquals(app.store.getCursor("signal")?.cursor, null);

  chosen = ["chat-sam"];
  const first = await app.poll(cur);
  assertEquals([first.inserted, first.account], [1, "Orta"]);
  assertEquals(app.store.getCursor("signal")?.cursor, { rowid: 3, chats: ["chat-sam"] });
  assertStringIncludes(JSON.stringify(app.store.untidedObservations(10)), "Can you call me?");
  assertEquals(JSON.stringify(app.store.untidedObservations(10)).includes("old, before"), false);

  // Family is chosen later: its recent history comes in through a narrowed request.
  chosen = ["chat-sam", "chat-family"];
  calls.length = 0;
  const second = await app.poll(cur);
  assertEquals(second.inserted, 1);
  assert(calls.some((c) => JSON.stringify(c.chats) === JSON.stringify(["chat-family"])));
  assertStringIncludes(JSON.stringify(app.store.untidedObservations(10)), "Lunch Sunday?");
  app.close();
});
