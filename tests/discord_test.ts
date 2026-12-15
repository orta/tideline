import { assert, assertEquals, assertStringIncludes } from "@std/assert";
import { fromFileUrl, join } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { toWant } from "../currents/discord/core/config.ts";
import { validateObservation } from "../daemon/schemas.ts";
import {
  compareId,
  type DiscordBatch,
  type DiscordMessage,
  type DiscordServer,
  idFromMs,
  renderText,
  toObservations,
} from "../currents/discord/core/map.ts";

const ME = "100000000000000001";
const NED = "100000000000000002";
const ELLE = "100000000000000003";
const GUILD = "937751382725886062";
const CROSSWORD = "200000000000000001";
const THREAD = "200000000000000002";
const DM = "200000000000000003";
const GROUP = "200000000000000004";
const T0 = Date.UTC(2026, 11, 12, 9, 0, 0);

let n = 0;
/** A message n minutes after T0, unless at is given. */
function msg(over: Partial<DiscordMessage>): DiscordMessage {
  n++;
  const ms = T0 + n * 60_000;
  return {
    id: (BigInt(idFromMs(ms)) + BigInt(n)).toString(),
    channel: CROSSWORD,
    at: new Date(ms).toISOString(),
    author: NED,
    authorName: "ned",
    text: "hi",
    ...over,
  };
}

function server(messages: DiscordMessage[], over: Partial<DiscordServer> = {}): DiscordServer {
  return {
    id: GUILD,
    name: "Puzzmo",
    channels: [
      { id: CROSSWORD, kind: "text", name: "big-crossword", fetchedAt: "2026-12-12T14:19:00Z" },
      {
        id: THREAD,
        kind: "thread",
        name: "Leaderboard counts",
        parent: CROSSWORD,
        parentName: "big-crossword",
        owner: ME,
      },
    ],
    messages,
    ...over,
  };
}

function dms(messages: DiscordMessage[]): DiscordServer {
  return {
    id: "@me",
    channels: [
      { id: DM, kind: "direct", people: ["ned"] },
      { id: GROUP, kind: "group", people: ["elle", "ned"] },
    ],
    messages,
  };
}

function batch(servers: DiscordServer[]): DiscordBatch {
  return { servers, chosen: servers.map((s) => s.id), self: { id: ME, name: "orta" } };
}

const all = (b: DiscordBatch) => new Set(b.servers.flatMap((s) => s.messages));
const names = (id: string) => ({ [NED]: "ned", [ME]: "orta" } as Record<string, string>)[id];

Deno.test("Discord text: mentions, channels, emoji and dates read as text; code and spoilers stay out", () => {
  const text = renderText(
    msg({
      text:
        `<@${ME}> see <#${CROSSWORD}> <:pikachu:123456789012345678> at <t:${
          Date.UTC(2026, 11, 4, 18, 30) / 1000
        }:F> ` +
        `ask <@&555555555555555555> ||it's 42|| \`ok\`\n\`\`\`\nexport X=1\nrm -rf /\n\`\`\``,
      mentions: [{ id: ME, name: "orta" }],
    }),
    names,
    (id) => (id === CROSSWORD ? "big-crossword" : undefined),
  );
  assertEquals(
    text,
    "@orta see #big-crossword :pikachu: at 2026-12-04 18:30 UTC ask @role [spoiler] `ok`\n" +
      "[code block, 2 lines]",
  );
  assertEquals(renderText(msg({ text: `<@!${ELLE}> hey` }), names), "@someone hey");
  assertEquals(renderText(msg({ text: "", attachments: 2 }), names), "[2 attachments]");
  assertEquals(
    renderText(msg({ text: "look", attachments: 1, sticker: "wave" }), names),
    "look [attachment] [sticker: wave]",
  );
  assertEquals(
    renderText(msg({ text: "read this", forwarded: true }), names),
    "Forwarded: read this",
  );
});

Deno.test("Discord ids compare exactly and come from times", () => {
  assertEquals(compareId("1448950913552044032", "1448950913552044031"), 1);
  assertEquals(compareId("999999999999999999", "1000000000000000000"), -1);
  const id = idFromMs(T0);
  assertEquals(Number((BigInt(id) >> 22n) + 1420070400000n), T0);
});

Deno.test("Discord: one observation per channel, thread and DM, with kinds", () => {
  n = 0;
  const b = batch([
    server([
      msg({ text: "is there a way to see the total number of solvers?" }),
      msg({ author: "300000000000000001", authorName: "Joinbot", type: 7, text: "" }),
      msg({ channel: THREAD, author: ELLE, authorName: "elle", text: "only by paging through" }),
      msg({ channel: "200000000000000099", text: "never asked for" }),
    ]),
    dms([
      msg({ channel: DM, text: "can you send me the stats by Friday?" }),
      msg({ channel: DM, author: ME, authorName: "orta", text: "yes, tonight" }),
      msg({
        channel: GROUP,
        author: ELLE,
        authorName: "elle",
        type: 19,
        text: "this one?",
        replyTo: { id: "1", author: ME, authorName: "orta", text: "which crossword was it?" },
      }),
    ]),
  ]);
  const obs = toObservations(b, all(b));

  assertEquals(obs.map((o) => [o.sourceRef, o.kind]), [
    [`discord:${GUILD}/${CROSSWORD}`, "channel"],
    [`discord:${GUILD}/${THREAD}`, "thread_reply"],
    [`discord:@me/${DM}`, "direct"],
    [`discord:@me/${GROUP}`, "mention"],
  ]);
  const text = JSON.stringify(obs);
  for (const gone of ["Joinbot", "never asked"]) assertEquals(text.includes(gone), false, gone);

  const [channel, thread, dm, group] = obs;
  assertEquals(
    channel.summary,
    "#big-crossword in Puzzmo, ned: is there a way to see the total number of solvers?",
  );
  const cp = channel.payload as Record<string, unknown>;
  assertEquals(cp.server, "Puzzmo");
  assertEquals(cp.seenAt, "2026-12-12T14:19:00Z");
  assertEquals(
    cp.url,
    `https://discord.com/channels/${GUILD}/${CROSSWORD}/${b.servers[0].messages[0].id}`,
  );
  assertEquals(
    thread.summary,
    "Thread “Leaderboard counts” in #big-crossword in Puzzmo, elle: only by paging through",
  );
  assertEquals((thread.payload as { thread: unknown }).thread, {
    name: "Leaderboard counts",
    yours: true,
  });
  assertEquals(dm.summary, "You to ned: yes, tonight (+1 more)");
  assertEquals(dm.actors, [{ system: "discord", handle: NED, name: "ned" }]);
  assertEquals((dm.payload as { lastFromYou: boolean }).lastFromYou, true);
  assertEquals(group.summary, "Group DM (elle, ned), elle: this one?");
  const gp = group.payload as { mentionsYou: boolean; messages: Record<string, string>[] };
  assertEquals(gp.mentionsYou, true);
  assertEquals(gp.messages[0].replyTo, "you: which crossword was it?");
});

Deno.test("Discord: only fresh messages count; unnamed places say so", () => {
  n = 0;
  const old = msg({ author: ME, authorName: "orta", text: "anyone around?" });
  const reply = msg({ author: ELLE, authorName: "elle", text: `<@${ME}> yes, what's up?` });
  reply.mentions = [{ id: ME, name: "orta" }];
  const b = batch([
    server([old, reply], {
      name: undefined,
      channels: [{ id: CROSSWORD, kind: "text", priority: true }],
    }),
  ]);
  const [obs] = toObservations(b, new Set([reply]));
  assertEquals(obs.kind, "mention");
  assertEquals(obs.summary, "a channel in an unnamed server, elle: @orta yes, what's up?");
  const p = obs.payload as { priority: boolean; newMessages: number };
  assertEquals([p.priority, p.newMessages], [true, 1]);
});

Deno.test("Discord: a thread's first message comes from its starter", () => {
  n = 0;
  const starter = msg({
    channel: THREAD,
    type: 21,
    text: "",
    replyTo: { id: "9", author: NED, authorName: "ned", text: "Should we add solver counts?" },
  });
  const later = msg({ channel: THREAD, author: ELLE, authorName: "elle", text: "+1" });
  const b = batch([server([starter, later], {
    channels: [{ id: THREAD, kind: "thread", name: "Solver counts" }],
  })]);
  const [obs] = toObservations(b, all(b));
  assertEquals(obs.kind, "channel");
  assertEquals((obs.payload as { thread: unknown }).thread, {
    name: "Solver counts",
    from: "ned",
    text: "Should we add solver counts?",
    yours: false,
  });
  assertEquals(obs.summary, "Thread “Solver counts” in a channel in Puzzmo, elle: +1");
});

Deno.test("Discord: a forum post is its own conversation, opened by its first message", () => {
  n = 0;
  const FORUM = "200000000000000005";
  const opening = msg({
    author: ELLE,
    authorName: "elle",
    text: "Saved streaks aren't showing up",
  });
  const post = opening.id;
  const reply = msg({ channel: post, text: "same here" });
  const posts = (messages: DiscordMessage[], owner = ELLE) =>
    batch([server(messages.map((m) => ({ ...m, channel: post })), {
      channels: [
        { id: FORUM, kind: "forum", name: "feedback" },
        {
          id: post,
          kind: "thread",
          name: "Saved streaks",
          parent: FORUM,
          parentName: "feedback",
          forum: true,
          owner,
        },
      ],
    })]);

  const b = posts([opening, reply]);
  const [obs] = toObservations(b, all(b));
  assert(validateObservation(obs), JSON.stringify(validateObservation.errors));
  assertEquals(obs.kind, "forum_post");
  assertEquals(obs.sourceRef, `discord:${GUILD}/${post}`);
  assertEquals(
    obs.summary,
    "Post “Saved streaks” in #feedback in Puzzmo, ned: same here (+1 more)",
  );
  const p = obs.payload as { conversationType: string; thread: unknown };
  assertEquals(p.conversationType, "forum_post");
  assertEquals(p.thread, {
    name: "Saved streaks",
    from: "elle",
    at: opening.at,
    text: "Saved streaks aren't showing up",
    forum: true,
    yours: false,
  });

  // A post the user started reads as a reply to them, like any thread of theirs.
  const mine = posts([opening, reply], ME);
  assertEquals(toObservations(mine, all(mine))[0].kind, "thread_reply");

  // One opened straight from Discord has no name on disk.
  const unnamed = posts([reply]);
  delete unnamed.servers[0].channels[1].name;
  assertEquals(
    toObservations(unnamed, all(unnamed))[0].summary,
    "A post in #feedback in Puzzmo, ned: same here",
  );
});

Deno.test("Discord channels file: strings or objects, malformed entries skipped", () => {
  assertEquals(
    toWant({
      servers: {
        [GUILD]: {
          name: "Puzzmo",
          channels: [
            "#big-crossword",
            CROSSWORD,
            { id: THREAD, name: "Solvers", star: true },
            {
              star: true,
            },
            "",
            { id: "not-an-id" },
          ],
        },
        "@me": { all: true },
        "Empty": { channels: [] },
        "Bad": null as unknown as Record<string, never>,
      },
    }),
    {
      [GUILD]: {
        channels: [{ name: "#big-crossword" }, { id: CROSSWORD }, {
          id: THREAD,
          name: "Solvers",
          star: true,
        }],
        all: false,
      },
      "@me": { channels: [], all: true },
    },
  );
});

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

Deno.test("the Discord current asks for what ext/channels.json names, and keeps a mark per channel", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-discord-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  const bundled = fromFileUrl(new URL("../currents/", import.meta.url));
  await installBundled(app.paths, bundled);
  const cur = (await app.currents()).find((c) => c.id === "discord")!;
  const file = join(cur.dir, "ext", "channels.json");

  // Installed with an empty channels file that explains itself; reinstalling keeps edits.
  const seeded = JSON.parse(await Deno.readTextFile(file));
  assertEquals(seeded.servers, {});
  assertStringIncludes(seeded.about, "Only servers turned on in Settings are ever read");
  await Deno.writeTextFile(
    file,
    JSON.stringify({
      servers: { [GUILD]: { channels: ["#big-crossword"] }, "@me": { all: true } },
    }),
  );
  await installBundled(app.paths, bundled);
  assertStringIncludes(await Deno.readTextFile(file), "#big-crossword");

  // Without the app there's no bridge: unavailable, not an error.
  assertEquals(await app.host.missingCapabilities(cur), ["discord.messages"]);

  n = 0;
  const now = Date.now();
  const at = (minutesAgo: number, over: Partial<DiscordMessage>) => {
    const ms = now - minutesAgo * 60_000;
    return msg({
      id: (BigInt(idFromMs(ms)) + BigInt(++n)).toString(),
      at: new Date(ms).toISOString(),
      ...over,
    });
  };
  let cache: DiscordMessage[] = [
    at(60 * 24 * 5, { text: "old, before the lookback" }),
    at(30, { text: "Anyone know when the next big crossword drops?" }),
  ];
  let chosen = [GUILD];
  const calls: { want: Record<string, unknown>; sinceMs: number }[] = [];
  app.bridge.capabilities = () => Promise.resolve(["notify", "discord.messages"]);
  app.bridge.call = <T>(method: string, params?: unknown) => {
    assertEquals(method, "discord.messages");
    const p = params as { want: Record<string, unknown>; sinceMs: number };
    calls.push(p);
    // What the app does: chosen servers only, messages at or after sinceMs.
    const ok = chosen.includes(GUILD) && GUILD in p.want;
    const s = server(cache.filter((m) => Date.parse(m.at) >= p.sinceMs));
    const b = batch(ok ? [s] : []);
    b.chosen = chosen;
    return Promise.resolve(b as T);
  };

  // Server off in Settings: nothing, and the cursor stays unset.
  chosen = [];
  assertEquals((await app.poll(cur)).inserted, 0);
  assertEquals(app.store.getCursor("discord")?.cursor ?? null, null);

  chosen = [GUILD];
  const first = await app.poll(cur);
  assertEquals([first.inserted, first.account], [1, "orta"]);
  assertEquals(calls.at(-1)!.want, {
    [GUILD]: { channels: [{ name: "#big-crossword" }], all: false },
    "@me": { channels: [], all: true },
  });
  let stored = JSON.stringify(app.store.untidedObservations(10));
  assertStringIncludes(stored, "next big crossword");
  assertEquals(stored.includes("old, before"), false);

  // Discord loads the channel again later, with a message sent in the meantime.
  cache = [...cache, at(5, { author: ELLE, authorName: "elle", text: "Friday, I think" })];
  assertEquals((await app.poll(cur)).inserted, 1);
  stored = JSON.stringify(app.store.untidedObservations(10));
  assertStringIncludes(stored, "Friday, I think");

  // Nothing new: nothing inserted.
  assertEquals((await app.poll(cur)).inserted, 0);
  const cursor = app.store.getCursor("discord")?.cursor as { seen: Record<string, string> };
  assert(cursor.seen[CROSSWORD]);
  app.close();
});
