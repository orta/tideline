import { assert, assertEquals, assertStringIncludes } from "@std/assert";
import { fromFileUrl, join } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { toWant } from "../currents/slack/core/config.ts";
import {
  compareTs,
  renderText,
  type SlackBatch,
  type SlackMessage,
  type SlackWorkspace,
  toObservations,
} from "../currents/slack/core/map.ts";

const ME = "UME";
const SAM = "USAM";
const PRIYA = "UPRIYA";
const T0 = Math.floor(Date.UTC(2026, 11, 12, 9, 0, 0) / 1000);

let n = 0;
/** A message n minutes after T0, unless ts is given. */
function msg(over: Partial<SlackMessage>): SlackMessage {
  n++;
  return {
    channel: "CENG",
    ts: `${T0 + n * 60}.000${String(n).padStart(3, "0")}`,
    user: SAM,
    text: "hi",
    files: 0,
    ...over,
  };
}

function workspace(messages: SlackMessage[], over: Partial<SlackWorkspace> = {}): SlackWorkspace {
  return {
    id: "TACME",
    name: "Acme",
    url: "https://acme.slack.com/",
    self: { id: ME, name: "Orta" },
    conversations: [
      { id: "CENG", kind: "channel", name: "#eng" },
      { id: "DSAM", kind: "im", name: "Sam Jones", user: SAM },
      { id: "GTRIO", kind: "mpim", name: "Sam Jones, Priya" },
    ],
    messages,
    roots: [],
    people: [{ id: SAM, name: "Sam Jones" }, { id: PRIYA, name: "Priya" }],
    ...over,
  };
}

function batch(messages: SlackMessage[], over: Partial<SlackWorkspace> = {}): SlackBatch {
  return { workspaces: [workspace(messages, over)], chosen: ["TACME"] };
}

const all = (b: SlackBatch) => new Set(b.workspaces.flatMap((w) => w.messages));
const names = (id: string) => ({ [SAM]: "Sam Jones", [ME]: "Orta" } as Record<string, string>)[id];

Deno.test("Slack text: mentions and links get names, code stays out", () => {
  const text = renderText(
    msg({
      text: "<@UME> can you check <#CENG|eng> and <https://acme.dev/pr/1|the PR>? " +
        "<!here> &lt;3 &amp; thanks <mailto:sam@acme.dev|sam@acme.dev>\n```\nexport X=1\nrm -rf /\n```",
    }),
    names,
  );
  assertEquals(
    text,
    "@Orta can you check #eng and the PR? @here <3 & thanks sam@acme.dev\n[code block, 2 lines]",
  );
  assertEquals(renderText(msg({ text: "<@UNOBODY> hey" }), names), "@someone hey");
  assertEquals(renderText(msg({ text: "", files: 2 }), names), "[2 attachments]");
  assertEquals(renderText(msg({ text: "look", files: 1 }), names), "look [attachment]");
});

Deno.test("Slack timestamps compare exactly", () => {
  assertEquals(compareTs("1796403868.566139", "1796403868.566138"), 1);
  assertEquals(compareTs("1796403868.566139", "1796403869.000000"), -1);
  assertEquals(compareTs("1796403868.5", "1796403868.500000"), 0);
});

Deno.test("Slack: one observation per conversation and per thread, with kinds", () => {
  n = 0;
  const root = msg({ user: ME, text: "Who can look at the flaky deploy?" });
  root.threadTs = root.ts;
  const b = batch([
    root,
    msg({ text: "Morning all" }),
    msg({ user: "UBOT", subtype: "channel_join", text: "<@UBOT> has joined the channel" }),
    msg({ threadTs: root.ts, user: PRIYA, text: "I can, after lunch" }),
    msg({ channel: "DSAM", text: "Can you send me the invoice by Friday?" }),
    msg({ channel: "DSAM", user: ME, text: "Yes, tonight" }),
    msg({ channel: "GTRIO", user: PRIYA, text: "<@UME> are you in on Thursday?" }),
    msg({ channel: "CUNCHOSEN", text: "never asked for" }),
  ]);
  const obs = toObservations(b, all(b));

  assertEquals(obs.map((o) => [o.sourceRef, o.kind]), [
    ["slack:TACME/CENG", "channel"],
    [`slack:TACME/CENG/${root.ts}`, "thread_reply"],
    ["slack:TACME/DSAM", "direct"],
    ["slack:TACME/GTRIO", "mention"],
  ]);
  const text = JSON.stringify(obs);
  for (const gone of ["has joined", "never asked"]) assertEquals(text.includes(gone), false, gone);

  const [channel, thread, dm, group] = obs;
  assertEquals(channel.summary, "#eng, Sam Jones: Morning all (+1 more)");
  assertEquals(thread.summary, "Thread in #eng, Priya: I can, after lunch");
  const tp = thread.payload as { thread: Record<string, unknown>; url: string };
  assertEquals(tp.thread, {
    from: "you",
    at: new Date((T0 + 60) * 1000).toISOString(),
    text: "Who can look at the flaky deploy?",
    yours: true,
  });
  assertEquals(
    tp.url,
    `https://acme.slack.com/archives/CENG/p${b.workspaces[0].messages[3].ts.replace(".", "")}` +
      `?thread_ts=${root.ts}&cid=CENG`,
  );
  assertEquals(dm.summary, "You to Sam Jones: Yes, tonight (+1 more)");
  assertEquals(dm.actors, [{ system: "slack", handle: SAM, name: "Sam Jones" }]);
  assertEquals((dm.payload as { lastFromYou: boolean }).lastFromYou, true);
  assertEquals(group.summary, "Group DM (Sam Jones, Priya), Priya: @Orta are you in on Thursday?");
  assertEquals((group.payload as { mentionsYou: boolean }).mentionsYou, true);
});

Deno.test("Slack: only fresh messages count, a thread root older than the batch is context", () => {
  n = 0;
  const root = msg({ text: "Release notes draft is up", replyUsers: [ME] });
  root.threadTs = root.ts;
  const seenReply = msg({ threadTs: root.ts, user: ME, text: "Looks good" });
  const newReply = msg({ threadTs: root.ts, text: "<!channel> one more change" });
  const b = batch([seenReply, newReply], { roots: [root] });
  b.workspaces[0].conversations[0].priority = true;
  const [obs] = toObservations(b, new Set([newReply]));
  assertEquals(obs.kind, "thread_reply");
  const p = obs.payload as {
    priority: boolean;
    newMessages: number;
    thread: { text: string };
    messages: { from: string; text: string }[];
  };
  assertEquals(p.priority, true);
  assertEquals(p.newMessages, 1);
  assertEquals(p.thread.text, "Release notes draft is up");
  assertEquals(p.messages.map((m) => `${m.from}: ${m.text}`), [
    "Sam Jones: @channel one more change",
  ]);
});

Deno.test("Slack: a huddle's chat says who was in the huddle, and keeps every line", () => {
  n = 0;
  const iso = (secs: number) => new Date(secs * 1000).toISOString();
  // A huddle the user was in. Its root has no thread_ts in the cache: the huddle makes it a root.
  const ours = msg({
    user: "USLACKBOT",
    subtype: "huddle_thread",
    text: "A huddle started",
    huddle: { participants: [SAM, ME, PRIYA], startedBy: SAM, end: T0 + 3600, ended: true },
  });
  const oursChat = [
    msg({ threadTs: ours.ts, text: "update the runbook" }),
    msg({ threadTs: ours.ts, user: ME, text: "send Priya the deck" }),
  ];
  // One the user wasn't in, still going, whose root is older than the batch.
  const theirs = msg({
    subtype: "huddle_thread",
    text: "",
    huddle: { participants: [SAM, PRIYA], ended: false },
  });
  theirs.threadTs = theirs.ts;
  const theirsChat = Array.from(
    { length: 14 },
    (_, i) => msg({ threadTs: theirs.ts, user: PRIYA, text: `TODO ${i}` }),
  );
  // A DM huddle whose room isn't cached: typing in its chat counts as being in it.
  const dm = msg({
    channel: "DSAM",
    subtype: "huddle_thread",
    text: "",
    huddle: { participants: [], ended: false },
  });
  const dmChat = msg({ channel: "DSAM", threadTs: dm.ts, user: ME, text: "I'll book the room" });

  const b = batch([ours, ...oursChat, ...theirsChat, dm, dmChat], { roots: [theirs] });
  const obs = toObservations(b, all(b));
  assertEquals(obs.map((o) => [o.sourceRef, o.kind]), [
    [`slack:TACME/CENG/${ours.ts}`, "huddle"],
    [`slack:TACME/CENG/${theirs.ts}`, "huddle"],
    [`slack:TACME/DSAM/${dm.ts}`, "direct"],
  ]);
  assertEquals(JSON.stringify(obs).includes("A huddle started"), false);

  type P = { thread: Record<string, unknown>; lastFromYou: boolean; messages: unknown[] };
  const [a, t, d] = obs.map((o) => o.payload as P);
  assertEquals(obs[0].summary, "Huddle chat in #eng, you: send Priya the deck (+1 more)");
  assertEquals(a.thread, {
    from: "Sam Jones",
    at: iso(Number(ours.ts.split(".")[0])),
    yours: true,
    huddle: { youWereIn: true, with: ["Sam Jones", "Priya"], endedAt: iso(T0 + 3600) },
  });
  assertEquals(a.lastFromYou, true);
  assertEquals(t.thread.yours, false);
  assertEquals(t.thread.huddle, { youWereIn: false, with: ["Sam Jones", "Priya"], ongoing: true });
  assertEquals(t.messages.length, 14);
  assertEquals(d.thread.huddle, { youWereIn: true, with: [], ongoing: true });
});

Deno.test("Slack channels file: strings or objects, malformed entries skipped", () => {
  assertEquals(
    toWant({
      workspaces: {
        TACME: {
          name: "Acme",
          channels: [
            "#eng",
            "C0123ABCD",
            { id: "C9", name: "#ops", star: true },
            { star: true },
            "",
          ],
        },
        "puma": { directMessages: true },
        TEMPTY: { name: "Nothing chosen", channels: [] },
        TBAD: null as unknown as Record<string, never>,
      },
    }),
    {
      TACME: {
        channels: [{ name: "#eng" }, { id: "C0123ABCD" }, { id: "C9", name: "#ops", star: true }],
        directMessages: false,
      },
      puma: { channels: [], directMessages: true },
    },
  );
});

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

Deno.test("the Slack current asks for what ext/channels.json names, and tracks threads apart", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-slack-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  const bundled = fromFileUrl(new URL("../currents/", import.meta.url));
  await installBundled(app.paths, bundled);
  const cur = (await app.currents()).find((c) => c.id === "slack")!;
  const file = join(cur.dir, "ext", "channels.json");

  // Installed with an empty channels file that explains itself; reinstalling keeps edits.
  const seeded = JSON.parse(await Deno.readTextFile(file));
  assertEquals(seeded.workspaces, {});
  assertStringIncludes(seeded.about, "Only workspaces turned on in Settings are ever read");
  await Deno.writeTextFile(file, JSON.stringify({ workspaces: { TACME: { channels: ["#eng"] } } }));
  await installBundled(app.paths, bundled);
  assertStringIncludes(await Deno.readTextFile(file), "#eng");

  // Without the app there's no bridge: unavailable, not an error.
  assertEquals(await app.host.missingCapabilities(cur), ["slack.messages"]);

  n = 0;
  const now = Math.floor(Date.now() / 1000);
  const at = (minutesAgo: number) => `${now - minutesAgo * 60}.000${String(++n).padStart(3, "0")}`;
  const root = msg({ ts: at(120), text: "Can someone own the outage writeup?" });
  root.threadTs = root.ts;
  let cache: SlackMessage[] = [
    msg({ ts: at(60 * 24 * 5), text: "old, before the lookback" }),
    root,
    msg({ ts: at(30), text: "Standup moved to 10" }),
  ];
  let chosen = ["TACME"];
  const calls: { want: Record<string, unknown>; sinceTs: string }[] = [];
  app.bridge.capabilities = () => Promise.resolve(["notify", "slack.messages"]);
  app.bridge.call = <T>(method: string, params?: unknown) => {
    assertEquals(method, "slack.messages");
    const p = params as { want: Record<string, unknown>; sinceTs: string };
    calls.push(p);
    // What the app does: chosen workspaces only, messages at or after sinceTs.
    const ok = chosen.includes("TACME") && "TACME" in p.want;
    const b = batch(ok ? cache.filter((m) => compareTs(m.ts, p.sinceTs) >= 0) : []);
    if (!ok) b.workspaces = [];
    b.chosen = chosen;
    return Promise.resolve(b as T);
  };

  // Workspace off in Settings: nothing, and the cursor stays unset.
  chosen = [];
  assertEquals((await app.poll(cur)).inserted, 0);
  assertEquals(app.store.getCursor("slack")?.cursor ?? null, null);

  chosen = ["TACME"];
  const first = await app.poll(cur);
  assertEquals([first.inserted, first.account], [1, "Orta"]);
  assertEquals(calls.at(-1)!.want, {
    TACME: { channels: [{ name: "#eng" }], directMessages: false },
  });
  let stored = JSON.stringify(app.store.untidedObservations(10));
  assertStringIncludes(stored, "Standup moved to 10");
  assertEquals(stored.includes("old, before"), false);

  // A reply that is older than the channel's newest message still counts: threads are tracked
  // apart from their channel.
  cache = [...cache, msg({ ts: at(45), threadTs: root.ts, user: PRIYA, text: "I'll take it" })];
  assertEquals((await app.poll(cur)).inserted, 1);
  stored = JSON.stringify(app.store.untidedObservations(10));
  assertStringIncludes(stored, "I'll take it");
  assertStringIncludes(stored, `slack:TACME/CENG/${root.ts}`);

  // Nothing new: nothing inserted.
  assertEquals((await app.poll(cur)).inserted, 0);
  const cursor = app.store.getCursor("slack")?.cursor as { seen: Record<string, string> };
  assert(cursor.seen.CENG && cursor.seen[`CENG/${root.ts}`]);
  app.close();
});
