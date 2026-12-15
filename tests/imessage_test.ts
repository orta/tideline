import { assert, assertEquals, assertStringIncludes } from "@std/assert";
import { fromFileUrl } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import {
  type IMessage,
  type IMessageBatch,
  renderText,
  toObservations,
} from "../currents/imessage/core/map.ts";

// Opaque ids, as the app sends them: never a number or address.
const ME = "h-me";
const SAM = "h-sam";
const PRIYA = "h-priya";
const STRANGER = "h-stranger";
const T0 = Date.UTC(2026, 11, 12, 9, 0, 0);

let row = 0;
function msg(over: Partial<IMessage>): IMessage {
  row++;
  return {
    rowid: row,
    chat: "chat-sam",
    sentAt: T0 + row * 60_000,
    fromMe: false,
    sender: SAM,
    text: "hi",
    attachments: 0,
    ...over,
  };
}

function batch(messages: IMessage[]): IMessageBatch {
  return {
    messages,
    chats: [
      { id: "chat-sam", type: "direct", name: "Sam Jones", handle: SAM },
      { id: "chat-family", type: "group", name: "Family" },
      { id: "chat-me", type: "note_to_self", name: "Note to Self" },
      {
        id: "chat-stranger",
        type: "direct",
        name: "Unknown contact",
        handle: STRANGER,
        service: "SMS",
      },
    ],
    people: [
      { handle: SAM, name: "Sam Jones" },
      { handle: PRIYA, name: "Priya" },
      { handle: STRANGER },
    ],
    self: { handles: [ME], name: "Orta" },
    maxRowid: row,
    chosen: ["chat-sam", "chat-family", "chat-me", "chat-stranger"],
  };
}

Deno.test("iMessage text: attachments become notes, code stays out", () => {
  assertEquals(
    renderText(msg({ text: "run this ```\nexport X=1\n``` please" })),
    "run this [code block] please",
  );
  assertEquals(renderText(msg({ text: "￼￼", attachments: 2 })), "[2 attachments]");
  assertEquals(renderText(msg({ text: "look￼", attachments: 1 })), "look [attachment]");
  assertEquals(
    renderText(msg({ text: "￼", attachments: 1, audio: true })),
    "[voice message]",
  );
  assertEquals(renderText(msg({ text: undefined })), "");
});

Deno.test("iMessage: one observation per chat, tapbacks and unsent messages never kept", () => {
  row = 0;
  const obs = toObservations(batch([
    msg({ text: "Can you send me the invoice by Friday?" }),
    msg({ fromMe: true, sender: undefined, text: "Yes, tonight" }),
    msg({ text: "Loved “Yes, tonight”", reaction: true }),
    msg({ text: "this was unsent", retracted: true }),
    msg({ text: "Sam named the conversation", event: true }),
    msg({ fromMe: true, sender: undefined, text: "send later", scheduled: true }),
    msg({ chat: "chat-family", sender: PRIYA, text: "Dinner at 7?" }),
    msg({ chat: "chat-family", sender: PRIYA, text: "Orta are you bringing dessert?" }),
    msg({ chat: "chat-me", fromMe: true, sender: undefined, text: "renew passport" }),
    msg({ chat: "chat-stranger", sender: STRANGER, text: "Is the bike still for sale?" }),
    msg({ chat: "chat-unchosen", text: "never asked for" }),
  ]));

  assertEquals(obs.map((o) => [o.sourceRef, o.kind]), [
    ["imessage:chat/chat-sam", "direct"],
    ["imessage:chat/chat-family", "group"],
    ["imessage:chat/chat-me", "note_to_self"],
    ["imessage:chat/chat-stranger", "direct"],
  ]);
  const all = JSON.stringify(obs);
  for (const gone of ["Loved", "unsent", "named the", "send later", "never asked"]) {
    assertEquals(all.includes(gone), false, gone);
  }

  const [sam, family, note, stranger] = obs;
  assertEquals(sam.summary, "You to Sam Jones: Yes, tonight (+1 more)");
  assertEquals(sam.actors, [{ system: "imessage", handle: SAM, name: "Sam Jones" }]);
  const p = sam.payload as { lastFromYou: boolean; messages: { from: string; text: string }[] };
  assertEquals(p.lastFromYou, true);
  assertEquals(p.messages.map((m) => `${m.from}: ${m.text}`), [
    "Sam Jones: Can you send me the invoice by Friday?",
    "you: Yes, tonight",
  ]);
  assertEquals("service" in (sam.payload as object), false);

  assertEquals(family.summary, "Family, Priya: Orta are you bringing dessert? (+1 more)");
  assertEquals(family.actors, [{ system: "imessage", handle: PRIYA, name: "Priya" }]);
  assertEquals(note.summary, "Note to self: renew passport");
  assertEquals(note.actors, []);

  // Someone not in Contacts: a handle with no name, so the identity graph doesn't learn a fake one.
  assertEquals(stranger.summary, "Unknown contact: Is the bike still for sale?");
  assertEquals(stranger.actors, [{ system: "imessage", handle: STRANGER }]);
  assertEquals((stranger.payload as { service?: string }).service, "SMS");
});

Deno.test("iMessage: mentions and replies to you make a group chat a mention", () => {
  row = 0;
  const kind = (m: Partial<IMessage>) =>
    toObservations(batch([msg({ chat: "chat-family", sender: PRIYA, ...m })]))[0].kind;
  assertEquals(kind({ text: "@Orta?", mentionsMe: true }), "mention");
  assertEquals(kind({ text: "agreed", replyToMe: true }), "mention");
  assertEquals(kind({ text: "agreed" }), "group");
  // Only other people's messages count.
  assertEquals(kind({ fromMe: true, sender: undefined, text: "x", replyToMe: true }), "group");
  // A direct chat stays direct.
  assertEquals(toObservations(batch([msg({ mentionsMe: true })]))[0].kind, "direct");
});

Deno.test("iMessage: a starred chat is flagged to the tide", () => {
  row = 0;
  const b = batch([
    msg({ text: "Can you pick up the kids at 4?" }),
    msg({ chat: "chat-family", sender: PRIYA }),
  ]);
  b.chats[0].priority = true;
  const [sam, family] = toObservations(b);
  assertEquals((sam.payload as { priority?: boolean }).priority, true);
  assertEquals("priority" in (family.payload as object), false);
});

Deno.test("iMessage: messaging yourself keeps one copy of each note", () => {
  row = 0;
  const [note] = toObservations(batch([
    msg({ chat: "chat-me", fromMe: true, sender: undefined, text: "buy milk" }),
    msg({ chat: "chat-me", sender: ME, text: "buy milk" }),
    msg({ chat: "chat-me", sender: ME, text: "call the vet" }),
  ]));
  const p = note.payload as { messages: { from: string; text: string }[] };
  assertEquals(p.messages.map((m) => `${m.from}: ${m.text}`), [
    "you: buy milk",
    "you: call the vet",
  ]);
  assertEquals(note.actors, []);
});

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

Deno.test("the iMessage current runs sandboxed and only asks the bridge, narrowing as chats are added", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-imessage-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  const bundled = fromFileUrl(new URL("../currents/", import.meta.url));
  await installBundled(app.paths, bundled);
  const cur = (await app.currents()).find((c) => c.id === "imessage")!;

  // Without the app there's no bridge: unavailable, not an error.
  assertEquals(await app.host.missingCapabilities(cur), ["imessage.messages"]);

  row = 0;
  let chosen: string[] = [];
  const calls: Record<string, unknown>[] = [];
  const store = [
    msg({ rowid: 1, text: "old, before the first poll", sentAt: Date.now() - 5 * 86_400_000 }),
    msg({ rowid: 2, text: "Can you call me?", sentAt: Date.now() - 3_600_000 }),
    msg({
      rowid: 3,
      chat: "chat-family",
      sender: PRIYA,
      text: "Lunch Sunday?",
      sentAt: Date.now() - 1_800_000,
    }),
  ];
  app.bridge.capabilities = () => Promise.resolve(["notify", "imessage.messages"]);
  app.bridge.call = <T>(method: string, params?: unknown) => {
    assertEquals(method, "imessage.messages");
    const p = params as { afterRowid: number; sinceMs: number; limit: number; chats?: string[] };
    calls.push(p);
    // What the app does: only chosen chats, narrowed by the current's request.
    const chats = p.chats ? chosen.filter((c) => p.chats!.includes(c)) : chosen;
    const b = batch(
      store.filter((m) =>
        m.rowid > p.afterRowid && m.sentAt! >= p.sinceMs && chats.includes(m.chat)
      ),
    );
    b.chats = b.chats.filter((c) => chats.includes(c.id));
    b.chosen = chosen;
    b.maxRowid = store.length;
    return Promise.resolve(b as T);
  };

  // Nothing chosen: no observations, and the cursor stays unset so choosing starts with history.
  assertEquals((await app.poll(cur)).inserted, 0);
  assertEquals(app.store.getCursor("imessage")?.cursor, null);

  chosen = ["chat-sam"];
  const first = await app.poll(cur);
  assertEquals([first.inserted, first.account], [1, "Orta"]);
  assertEquals(app.store.getCursor("imessage")?.cursor, { rowid: 3, chats: ["chat-sam"] });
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
