import { parseArgs } from "@std/cli/parse-args";
import { resolve } from "@std/path";
import { Tideline } from "./app.ts";
import { gitFolders, setGitFolders, writeDefaultConfig } from "./config.ts";
import { factorsFor, theLine, visibility } from "./fade.ts";
import { approveManifest, installBundled } from "./host/install.ts";
import { consoleLogger } from "./log.ts";
import { findRepos, gitPushes } from "./native/git.ts";
import { Scheduler } from "./scheduler.ts";
import { ALREADY_RUNNING_EXIT, AlreadyRunning, DaemonServer } from "./server.ts";
import type { ActionKind, Item } from "./store/store.ts";
import { ago, clean, errorMessage, truncate } from "./util.ts";
import type { TideBackendName } from "./config.ts";

const HELP = `tideline: ephemeral TODOs from your sources

Setup
  init                          create data dirs and install the bundled currents
  currents                      list installed currents and their state
  currents approve <id>         accept a current's new manifest permissions
  secret set <current> <key>    store a secret read from stdin
                                  e.g. gh auth token | tideline secret set github token
  git folders                   the folders whose repositories the git current reads pushes from
  git add <folder> | git remove <folder>
  git check [--days n]          the pushes it finds, without storing anything

Running
  poll [<current>]              poll currents now
  tide [--dry-run] [--backend claude-cli|fake] [--model m]
                                reconcile new observations into items
  daemon [--verbose]            poll, tide and wash out on a schedule, and serve the app
                                  over a Unix socket in the data folder

The line
  line                          floating items, most visible first
  kept                          items you've kept
  show <n>                      one item with its people and evidence
  keep <n> | dismiss <n> | done <n> | reopen <n>
                                when a tide thinks a kept item is done, done <n> says yes and
                                  keep <n> says not yet

Inspecting
  people                        everyone linked to items
  tides [--limit n]             recent tide runs, with cost
  obs [--limit n]               recent observations
`;

async function main(argv: string[]): Promise<number> {
  const args = parseArgs(argv, {
    boolean: ["dry-run", "verbose", "help", "force"],
    string: ["backend", "model", "limit", "days"],
    alias: { h: "help", v: "verbose" },
  });
  const [cmd, ...rest] = args._.map(String);
  if (!cmd || args.help || cmd === "help") {
    console.log(HELP);
    return 0;
  }

  const app = await Tideline.open({ log: consoleLogger(args.verbose ? "debug" : "info") });
  try {
    switch (cmd) {
      case "init":
        return await init(app);
      case "currents":
        return rest[0] === "approve" ? await approve(app, rest[1]) : await currents(app);
      case "secret":
        return await secret(app, rest);
      case "git":
        return await gitCommand(app, rest, Number(args.days ?? 2));
      case "poll":
        return await poll(app, rest[0]);
      case "tide":
        return await tide(app, args);
      case "daemon":
        return await daemon(app);
      case "line":
        return line(app);
      case "kept":
        return kept(app);
      case "show":
        return show(app, rest[0]);
      case "keep":
      case "dismiss":
      case "done":
      case "reopen":
        return act(app, cmd, rest[0]);
      case "people":
        return people(app);
      case "tides":
        return tides(app, Number(args.limit ?? 10));
      case "obs":
        return obs(app, Number(args.limit ?? 20));
      default:
        console.error(`Unknown command "${cmd}". Run tideline help.`);
        return 2;
    }
  } finally {
    app.close();
  }
}

// ---- setup -------------------------------------------------------------------------------

async function init(app: Tideline): Promise<number> {
  if (await writeDefaultConfig(app.paths)) console.log(`Wrote ${app.paths.configFile}`);
  for (const r of await installBundled(app.paths)) {
    if (r.action === "needs-approval") {
      console.log(`  ${r.id}: core updated, but the new manifest asks for more:`);
      for (const c of r.changes ?? []) console.log(`      + ${c}`);
      console.log(`    run: tideline currents approve ${r.id}`);
    } else {
      console.log(`  ${r.id}: ${r.action}`);
    }
  }
  console.log(`\nData:    ${app.paths.data}`);
  console.log(`Machine: ${app.machine}${app.isTideMachine() ? " (runs tides)" : ""}`);
  await printMissingSecrets(app);
  return 0;
}

async function approve(app: Tideline, id: string | undefined): Promise<number> {
  if (!id) return usage("currents approve <id>");
  const changes = await approveManifest(app.paths, id);
  console.log(
    changes.length
      ? `Approved ${id}:\n${changes.map((c) => `  + ${c}`).join("\n")}`
      : `${id}: nothing new to approve`,
  );
  return 0;
}

async function currents(app: Tideline): Promise<number> {
  const list = await app.currents();
  if (list.length === 0) {
    console.log("No currents installed. Run: tideline init");
    return 0;
  }
  for (const cur of list) {
    const state = app.store.getCursor(cur.id);
    const missingCaps = await app.host.missingCapabilities(cur);
    const missingSecrets = [];
    for (const key of cur.manifest.secrets) {
      if (await app.secrets.get(cur.id, key) === undefined) missingSecrets.push(key);
    }
    const status = missingCaps.length
      ? `unavailable on ${Deno.build.os} (needs ${missingCaps.join(", ")})`
      : missingSecrets.length
      ? `needs secret ${missingSecrets.join(", ")}`
      : state?.lastError
      ? `error: ${truncate(clean(state.lastError), 120)}`
      : "ok";
    const polled = state?.polledAt ? `polled ${ago(state.polledAt)} ago` : "never polled";
    console.log(
      `${
        cur.id.padEnd(10)
      } v${cur.manifest.version}  every ${cur.manifest.schedule.everyMinutes}m  ${polled}  ${status}`,
    );
    console.log(`${"".padEnd(10)} net: ${cur.manifest.net.join(", ") || "none"}`);
  }
  return 0;
}

async function secret(app: Tideline, rest: string[]): Promise<number> {
  const [sub, currentId, key] = rest;
  if (sub !== "set" || !currentId || !key) return usage("secret set <current> <key>");
  if (Deno.stdin.isTerminal()) {
    console.error(`Pipe the value in, so it isn't echoed or kept in shell history:
  gh auth token | tideline secret set ${currentId} ${key}`);
    return 2;
  }
  const cur = (await app.currents()).find((c) => c.id === currentId);
  if (!cur) {
    console.error(
      `No current ${currentId}. Installed: ${
        (await app.currents()).map((c) => c.id).join(", ") || "none (run tideline init)"
      }`,
    );
    return 1;
  }
  const value = await new Response(Deno.stdin.readable).text();
  const { changed } = await app.setSecret(cur, key, value);
  // A new token may be a different account, so the current starts over on its next poll.
  if (changed) app.store.forgetCursor(cur.id);
  console.log(
    changed ? `Stored ${currentId}/${key} in ${app.paths.secretsFile}` : "Unchanged.",
  );
  return 0;
}

async function printMissingSecrets(app: Tideline): Promise<void> {
  for (const cur of await app.currents()) {
    for (const key of cur.manifest.secrets) {
      if (await app.secrets.get(cur.id, key) === undefined) {
        const hint = cur.id === "github" && key === "token" ? "gh auth token | " : "<value> | ";
        console.log(
          `\n${cur.id} needs a ${key}:\n  ${hint}deno task tideline secret set ${cur.id} ${key}`,
        );
      }
    }
  }
}

// ---- running -----------------------------------------------------------------------------

async function poll(app: Tideline, only?: string): Promise<number> {
  const list = (await app.currents()).filter((c) => !only || c.id === only);
  if (list.length === 0) {
    console.error(
      only ? `No current called ${only}.` : "No currents installed. Run: tideline init",
    );
    return 1;
  }
  let failed = 0;
  for (const cur of list) {
    const missing = await app.host.missingCapabilities(cur);
    if (missing.length > 0) {
      // e.g. Signal: only the macOS app can read it, so only the daemon polls it, while the app runs.
      console.log(`${cur.id}: skipped, needs ${missing.join(", ")} from the macOS app`);
      continue;
    }
    const unset = await app.missingSecrets(cur);
    if (unset.length > 0 && !only) {
      console.log(`${cur.id}: skipped, not set up (tideline secret set ${cur.id} ${unset[0]})`);
      continue;
    }
    try {
      const { inserted, seen } = await app.poll(cur);
      console.log(`${cur.id}: ${seen} observations, ${inserted} new`);
    } catch (e) {
      failed++;
      console.error(`${cur.id}: ${errorMessage(e)}`);
    }
  }
  const pending = app.store.untidedSummary().reduce((n, p) => n + p.count, 0);
  if (pending > 0) console.log(`${pending} observations waiting for a tide.`);
  return failed ? 1 : 0;
}

async function tide(
  app: Tideline,
  args: { "dry-run": boolean; force: boolean; backend?: string; model?: string },
): Promise<number> {
  if (!app.isTideMachine() && !args.force) {
    console.error(
      "This machine doesn't run tides (another one does). Use --force to run one anyway.",
    );
    return 1;
  }
  const backend = await app.backend(args.backend as TideBackendName | undefined, args.model);
  const outcome = await app.tide({ backend, dryRun: args["dry-run"] });
  if (!outcome) {
    console.log("Nothing new to reconcile.");
    return 0;
  }
  if (outcome.status === "error") {
    console.error(`Tide failed after ${(outcome.durationMs / 1000).toFixed(1)}s: ${outcome.error}`);
    return 1;
  }
  const cost = outcome.costUsd !== undefined ? `, $${outcome.costUsd.toFixed(4)}` : "";
  console.log(
    `${
      args["dry-run"] ? "Dry run: " : ""
    }${outcome.observations} observations → ${outcome.accepted.length} ops` +
      `${outcome.rejected.length ? ` (${outcome.rejected.length} rejected)` : ""}` +
      ` via ${backend.name}${outcome.model ? `/${outcome.model}` : ""}` +
      ` in ${(outcome.durationMs / 1000).toFixed(1)}s${cost}`,
  );
  if (args["dry-run"]) {
    console.log(JSON.stringify({ ops: outcome.accepted, rejected: outcome.rejected }, null, 2));
    return 0;
  }
  for (const r of outcome.rejected) console.log(`  rejected: ${r.reason}`);
  for (const id of outcome.createdItems) {
    const item = app.store.getItem(id);
    if (item) console.log(`  new #${item.alias}  ${clean(item.title)}`);
  }
  return 0;
}

async function daemon(app: Tideline): Promise<number> {
  // A long-lived process shouldn't depend on where it was started: if that folder is deleted (an
  // app update replacing its bundle, say), every later spawn fails resolving its cwd.
  Deno.chdir(app.paths.state);
  let server: DaemonServer | undefined;
  const scheduler = new Scheduler(app, { changed: () => server?.changed() });
  try {
    server = await DaemonServer.start(app, scheduler);
  } catch (e) {
    if (e instanceof AlreadyRunning) {
      console.error(e.message);
      return ALREADY_RUNNING_EXIT;
    }
    throw e;
  }
  const controller = new AbortController();
  for (const sig of ["SIGINT", "SIGTERM"] as const) {
    Deno.addSignalListener(sig, () => controller.abort());
  }
  app.log.info(`listening on ${app.paths.socket} (deno ${Deno.version.deno}, ${Deno.execPath()})`);
  await setUp(app);
  await scheduler.run(controller.signal);
  await server.close();
  return 0;
}

/**
 * What `init` does, quietly. The macOS app never runs `init`, so its first launch sets up here.
 * Later starts refresh each current's core after an update. A core whose new manifest asks for
 * more keeps the old manifest until `tideline currents approve`.
 */
async function setUp(app: Tideline): Promise<void> {
  try {
    await writeDefaultConfig(app.paths);
    for (const r of await installBundled(app.paths)) {
      if (r.action === "installed") app.log.info(`installed current ${r.id}`);
      if (r.action === "needs-approval") {
        app.log.warn(
          `${r.id} was updated and asks for more (${r.changes?.join(", ")}); ` +
            `run: tideline currents approve ${r.id}`,
        );
      }
    }
  } catch (e) {
    app.log.error(`couldn't install the bundled currents: ${errorMessage(e)}`);
  }
}

async function gitCommand(app: Tideline, rest: string[], days: number): Promise<number> {
  const [sub, ...folders] = rest;
  const current = await gitFolders(app.paths);
  if (sub === "add" || sub === "remove") {
    if (folders.length === 0) return usage(`git ${sub} <folder>`);
    let next: string[];
    if (sub === "add") {
      next = [...current, ...folders];
    } else {
      const home = Deno.env.get("HOME") ?? "";
      const gone = new Set(folders.map((f) => {
        const path = f === "~" || f.startsWith("~/") ? home + f.slice(1) : resolve(f);
        return path.length > 1 ? path.replace(/\/+$/, "") : path;
      }));
      next = current.filter((f) => !gone.has(f));
      if (next.length === current.length) {
        console.error(`Not one of the git folders: ${folders.join(", ")}`);
        return 1;
      }
    }
    await setGitFolders(app.paths, next);
    return await gitCommand(app, ["folders"], days);
  }
  if (sub === "check") {
    if (current.length === 0) {
      console.log("No git folders yet. Add one: tideline git add ~/dev");
      return 0;
    }
    const started = performance.now();
    const res = await gitPushes(current, { sinceMs: Date.now() - days * 86_400_000 });
    const ms = Math.round(performance.now() - started);
    console.log(
      `${res.repos} repositories, ${res.pushes.length} pushes in the last ${days} days (${ms} ms)\n`,
    );
    for (const p of res.pushes) {
      const n = p.commits.length + p.more;
      console.log(
        `  ${ago(new Date(p.at).toISOString()).padStart(4)}  ${
          p.slug ?? p.repo
        } ${p.branch}  ${n} commit${n === 1 ? "" : "s"} of yours${p.before ? "" : ", new branch"}`,
      );
      for (const c of p.commits.slice(0, 3)) {
        console.log(`          ${truncate(clean(c.subject), 90)}`);
      }
    }
    return 0;
  }
  if (sub !== undefined && sub !== "folders") {
    return usage("git folders | add <folder> | remove <folder> | check");
  }
  if (current.length === 0) {
    console.log("No git folders yet. Add one: tideline git add ~/dev");
    return 0;
  }
  for (const f of current) {
    const n = (await findRepos([f], { fresh: true })).length;
    console.log(`  ${f}  ${n} repositor${n === 1 ? "y" : "ies"}`);
  }
  return 0;
}

// ---- the line ----------------------------------------------------------------------------

function line(app: Tideline): number {
  const entries = theLine(app.store);
  if (entries.length === 0) {
    console.log("The line is empty.");
    return 0;
  }
  console.log(`The line (${entries.length} floating):\n`);
  for (const { item, visibility } of entries) {
    console.log(`  ${itemLine(app, item, bar(visibility))}`);
  }
  console.log("\nkeep <n> · dismiss <n> · show <n>");
  return 0;
}

function kept(app: Tideline): number {
  const items = app.store.listItems(["kept"]);
  if (items.length === 0) {
    console.log("Nothing kept yet. Keep something from the line: tideline keep <n>");
    return 0;
  }
  for (const item of items) {
    console.log(`  ${itemLine(app, item)}`);
    const s = app.store.pendingDoneSuggestion(item);
    if (s) {
      console.log(
        `        Done? ${clean(s.reason)}  (done ${item.alias} · keep ${item.alias} for not yet)`,
      );
    }
  }
  return 0;
}

function itemLine(app: Tideline, item: Item, prefix = ""): string {
  const people = app.store.itemPeople(item.id)
    .filter((p) => !p.isSelf && p.role !== "should_tell")
    .map((p) => (p.role === "waiting_on" ? `waiting on ${p.displayName}` : p.displayName));
  const meta = [...new Set(people)].slice(0, 3).join(", ");
  return [
    `#${String(item.alias).padEnd(4)}`,
    prefix,
    truncate(clean(item.title), 70).padEnd(70),
    meta ? `${clean(meta)} ·` : "",
    ago(item.lastEvidenceAt),
  ].filter(Boolean).join(" ");
}

function bar(v: number): string {
  const filled = Math.max(1, Math.round(v * 5));
  return "●".repeat(filled) + "○".repeat(5 - filled);
}

function show(app: Tideline, ref: string | undefined): number {
  const item = findItem(app, ref);
  if (!item) return 1;
  const rates = app.store.dismissRates(new Date(Date.now() - 30 * 86_400_000).toISOString());
  const vis = visibility(factorsFor(app.store, item, rates), new Date());
  console.log(`#${item.alias}  ${clean(item.title)}`);
  console.log(
    `${item.status} · importance ${item.importance.toFixed(2)}` +
      (item.status === "floating" ? ` · visibility ${vis.toFixed(2)}` : "") +
      ` · last activity ${ago(item.lastEvidenceAt)} ago`,
  );
  if (item.notes) console.log(`\n${clean(item.notes)}`);
  const suggestion = app.store.pendingDoneSuggestion(item);
  if (suggestion) {
    console.log(`\nDone? ${clean(suggestion.reason)}`);
    console.log(`  done ${item.alias} to close it, keep ${item.alias} for not yet`);
  }

  const people = app.store.itemPeople(item.id).filter((p) => !p.isSelf);
  if (people.length) {
    console.log("\nPeople:");
    for (const p of people) {
      const ids = p.identities.map((i) => `${i.system}:${i.handle}`).join(", ");
      console.log(
        `  ${clean(p.displayName)} (${p.role}) ${clean(ids)}${
          p.note ? `: "${clean(p.note)}"` : ""
        }`,
      );
    }
  }
  console.log("\nEvidence:");
  for (const o of app.store.observationsForItem(item.id)) {
    console.log(
      `  ${ago(o.occurredAt).padStart(4)}  ${o.currentId}  ${truncate(clean(o.summary), 110)}`,
    );
    const url = (o.payload as { url?: unknown })?.url;
    if (typeof url === "string" && url.startsWith("https://")) console.log(`        ${clean(url)}`);
  }
  return 0;
}

function act(app: Tideline, kind: ActionKind, ref: string | undefined): number {
  const item = findItem(app, ref);
  if (!item) return 1;
  const notYet = kind === "keep" && app.store.pendingDoneSuggestion(item) !== null;
  const status = app.store.recordAction(item.id, kind, app.machine);
  const verb = { keep: "Kept", dismiss: "Dismissed", done: "Done", reopen: "Reopened" }[kind];
  console.log(
    `${verb} #${item.alias}: ${clean(item.title)}${
      notYet ? " (not done yet)" : status === item.status ? " (no change)" : ""
    }`,
  );
  if (kind === "done") {
    for (const p of app.store.itemPeople(item.id).filter((p) => p.role === "should_tell")) {
      console.log(`  Tell ${clean(p.displayName)}?${p.note ? ` ${clean(p.note)}` : ""}`);
    }
  }
  return 0;
}

function findItem(app: Tideline, ref: string | undefined): Item | null {
  const n = Number(String(ref ?? "").replace(/^#/, ""));
  if (!Number.isInteger(n) || n <= 0) {
    usage("<command> <item number>, e.g. keep 12");
    return null;
  }
  const item = app.store.itemByAlias(n);
  if (!item) console.error(`No item #${n}.`);
  return item;
}

// ---- inspecting --------------------------------------------------------------------------

function people(app: Tideline): number {
  for (const p of app.store.listPeople()) {
    const ids = p.identities.map((i) => `${i.system}:${i.handle}`).join(", ");
    console.log(
      `  ${clean(p.displayName).padEnd(20)} ${clean(ids).padEnd(40)} ${
        p.isSelf ? "(you)" : `${p.openItems} open`
      }`,
    );
  }
  return 0;
}

function tides(app: Tideline, limit: number): number {
  const rows = app.store.recentTides(limit);
  if (rows.length === 0) {
    console.log("No tides yet.");
    return 0;
  }
  for (const t of rows) {
    const ops = t.ops ? `${t.ops.length} ops` : "";
    const rejected = t.rejectedOps?.length ? `, ${t.rejectedOps.length} rejected` : "";
    const cost = t.costUsd !== null ? `$${t.costUsd.toFixed(4)}` : "";
    const secs = t.durationMs !== null ? `${(t.durationMs / 1000).toFixed(1)}s` : "";
    console.log(
      [
        `${ago(t.startedAt).padStart(4)} ago`,
        t.status.padEnd(7),
        `${t.backend}${t.model ? `/${t.model}` : ""}`.padEnd(28),
        `${t.observationCount} obs`.padEnd(7),
        `${ops}${rejected}`.padEnd(22),
        cost.padEnd(9),
        secs,
      ].join("  "),
    );
    if (t.error) console.log(`        ${truncate(clean(t.error), 140)}`);
  }
  return 0;
}

function obs(app: Tideline, limit: number): number {
  for (const o of app.store.recentObservations(limit)) {
    console.log(
      `  ${ago(o.occurredAt).padStart(4)}  ${o.currentId.padEnd(8)} ${o.kind.padEnd(18)} ${
        truncate(clean(o.summary), 100)
      }`,
    );
  }
  return 0;
}

function usage(text: string): number {
  console.error(`Usage: tideline ${text}`);
  return 2;
}

if (import.meta.main) {
  try {
    Deno.exit(await main(Deno.args));
  } catch (e) {
    console.error(errorMessage(e));
    Deno.exit(1);
  }
}
