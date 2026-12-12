# Tideline

A TODO app for macOS and Linux built around a background **context daemon**. The daemon watches the
user's sources (Slack, Discord, GitHub, calendar, calls) and keeps a whiteboard of _ephemeral_ TODOs
that fade unless claimed. The user types into a single text input; like Fantastical's
natural-language parsing, Tideline tries to link what they type to those floating items, the people
involved, and dates.

Two ideas set it apart from existing tools:

1. **Ephemeral by default.** What the daemon surfaces is not a task until the user keeps it.
   Unclaimed items fade and expire. (Prior systems such as Cortana Commitments died from noise;
   fading is the answer to that.)
2. **People are first-class.** Items record who cares about them, and "remember to tell X" is a
   built-in behaviour. Shared lists and notes onto other people's lists come later.

## Vocabulary (use these in code, UI and docs)

| Concept                                                 | Term                                              |
| ------------------------------------------------------- | ------------------------------------------------- |
| Background LLM pass that reconciles new data into items | **tide** (a heartbeat run)                        |
| Floating, unclaimed items                               | **the line** / washed-up items                    |
| Claiming an item                                        | **keep**                                          |
| Expiry or decay                                         | **wash out**                                      |
| Source plugins                                          | **currents** (e.g. GitHub current, Slack current) |
| Raw plugin output                                       | **observations**                                  |

## Platforms

Tideline runs on **macOS and Linux**. The daemon, store, tide, CLI and any current that only needs
the network are platform-neutral Deno code. Everything platform-specific sits behind the **native
bridge**, which is a per-platform capability layer:

| Capability                           | macOS                                                                                          | Linux                                                                      |
| ------------------------------------ | ---------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| secrets                              | Keychain (via the Swift app)                                                                   | Secret Service (`secret-tool`) on a desktop; a 0600 file on a headless box |
| `notify`                             | Swift app                                                                                      | `notify-send`, or nothing when headless                                    |
| `calendar.events`                    | EventKit                                                                                       | none: use a CalDAV / Google Calendar current                               |
| `contacts.lookup`                    | Contacts                                                                                       | none: CardDAV or an import                                                 |
| `ax.readWindow`                      | Accessibility API                                                                              | none                                                                       |
| `audio.capture` / `audio.transcribe` | ScreenCaptureKit + on-device speech                                                            | PipeWire, later                                                            |
| `signal.messages`                    | Signal Desktop's database: the app reads its key from the Keychain and opens it with SQLCipher | none                                                                       |
| `slack.messages`                     | Slack Desktop's IndexedDB cache, which the app decodes                                         | none: a Slack current on Linux would need the Slack API                    |

The daemon asks the bridge which capabilities it has. A current whose manifest needs a capability
the platform lacks is shown as **unavailable**; it never half-runs. The scheduler skips it, and the
app doesn't count it as a problem.

A current whose secrets aren't set is **not set up**. The scheduler skips that too, rather than
logging an error every poll; setting the secret polls it at once. The app asks for setup only while
no source is connected. After that, the rest are optional and wait in Settings.

**Signal** (`currents/signal`, `app/Sources/Tideline/Signal.swift`):

- The app answers `signal.messages` only for the chats the user chose in Settings. A current may
  pass `chats` to narrow that set, never to widen it. Starred chats (Settings ★) arrive with
  `priority: true`, and the HINT tells the tide to rate requests and plans there at 0.8 or more.
- It sends a projection, not raw rows. Signal's JSON holds attachment, profile and group keys. Phone
  numbers never cross.
- Opening the database is what prompts for the Keychain. With no chats chosen, the app answers
  without opening it, so background polls never prompt.
- The current skips disappearing, view-once and deleted messages and stories. It replaces monospace
  with `[code]` and spoilers with `[spoiler]`.

**Slack** (`currents/slack`, `app/Sources/Tideline/Slack.swift`):

- Slack's web client keeps its state (channels, people, recent messages) in IndexedDB. Chromium
  stores each workspace's state as a Snappy-compressed blob of V8-serialized values and rewrites it
  every few minutes. The app decodes those (`ChromiumValue.swift`): no token, no network, no admin
  approval. Only what Slack has loaded is there, so a channel the user never opens may have no
  messages.
- Reach and notice are split. The app answers `slack.messages` only for the workspaces turned on in
  Settings. Which conversations to read is the current's `ext/channels.json`, by id or by name
  (`#incidents`, `@sam`). Settings writes it, and an agent may edit it ("also watch #incidents")
  because it only changes what the current notices. Starred ones arrive with `priority: true`.
- Reading another app's container may make macOS ask about data from other apps. With no workspace
  turned on, the app answers without reading anything.
- It sends a projection: names and message text, never the emails, phone numbers or tokens in the
  cache. One observation per conversation and one per thread. The cursor tracks threads apart from
  their channel, so replies loaded late still count.
- Settings' "Select Channels I've Talked In This Week" chooses every conversation where the cache
  holds a message from the user in the last 7 days.
- A huddle's chat is the thread under its `huddle_thread` message. The app passes who joined (from
  its `room`), and the current marks those observations `huddle` with `payload.thread.huddle`.
  Typing in the chat counts as being in the huddle, for when the cache lacks the room. The HINT
  treats one-off lines there as likely to-dos, one item each, when the user was in the huddle.
- Links open in Slack Desktop, not a browser: `ItemLink.swift` turns a permalink into
  `slack://channel?team=…&id=…&message=…`. The team comes from the link's host, noted
  (`slackTeamsByHost`) whenever the cache is read. With no Slack or an unknown host, the https link
  opens as before. Item URLs themselves stay https, for the CLI and Linux.

**Email** (`currents/jmap`):

- It reads Fastmail over JMAP with a read-only API token, and reaches only `api.fastmail.com`.
  Another JMAP provider needs its session URL in core and its host in the manifest.
- It reads the inbox and Sent, and makes one observation per thread. Quoted replies and signatures
  are cut.
- Mailing lists, newsletters and automated mail are dropped in core, before any body is fetched, so
  they never reach the store. Core tells them apart by `List-Id`, `List-Unsubscribe`, `Precedence`,
  `Auto-Submitted` and no-reply senders.
- Email is the lowest-priority source:
  - `priority: "low"` in its manifest puts its observations behind every other current's in a tide.
  - It has no urgent kinds.
  - The HINT keeps importance at 0.3 by default and never above 0.6, so email never notifies.

**Embeddings run inside the daemon on both platforms** (a small local embedding model), not through
NLEmbedding, so vectors from the two machines are comparable.

Platform plumbing:

- **Paths:**
  - macOS: everything under `~/Library/Application Support/Tideline/`.
  - Linux: XDG folders. Data goes in `$XDG_DATA_HOME/tideline`, config in
    `$XDG_CONFIG_HOME/tideline` and state in `$XDG_STATE_HOME/tideline`.
  - `TIDELINE_HOME` overrides both, which is useful for tests and dev.
- **Supervision:** on macOS the app keeps the daemon running as a login item (SMAppService). On
  Linux it's a systemd user unit with `Restart=on-failure`, plus `loginctl enable-linger` if it
  should run while the user is logged out.
- **Shipping:** ship a `deno` binary alongside the daemon's sources. Do not use `deno compile`: each
  current runs as a `deno run` subprocess, so the runtime has to be present.
  - The app bundles a pinned Deno at `Contents/MacOS/deno`. `app/build.sh` pins the version and each
    arch's zip checksum, checks the Deno Land signature (team `2H4KBF436B`) and caches it in
    `app/.cache/`. Bump all of these together, and run the tests on the new version first.
  - The daemon runs with `--frozen` against the bundled `deno.lock`, so it never writes into the
    signed bundle. Modules still download into the user's Deno cache on first run.
  - `app/build.sh` signs with `TIDELINE_SIGN_IDENTITY`, or else the first Apple Development
    identity. Never sign ad hoc unless there's no identity. macOS ties what the user allowed
    (Keychain "Always Allow" for Signal's key, reading Slack's data, Accessibility) to the app's
    designated requirement. Ad hoc, that's the build's hash, so every rebuild asks again.
- **Working directory:** a long-lived process must never run from a folder that can vanish. An app
  update replaces the bundle, and Deno resolves even an absolute spawn `cwd` against its own cwd, so
  every spawn would fail with "failed resolving cwd". The app starts the daemon in the data folder
  (naming `--config` explicitly), and `daemon` then `chdir`s to the state folder.

## Architecture

```
Tideline.app (Swift, signed; macOS only)
  ├─ Menu bar + input panel (SwiftUI)
  ├─ NativeBridge: JSON-RPC over a Unix socket (two-way)
  │    app serves: ax.readWindow · calendar.events · contacts.lookup · audio.capture/transcribe · keychain · notify
  │    daemon serves: hello · line · item.context · status · act · submit · secrets.set · tideNow  and pushes items.changed
  └─ Supervises the daemon (restarts it on crash); Open at Login via SMAppService

daemon (Deno; same code on macOS and Linux)
  ├─ Scheduler
  ├─ Plugin host: one Deno subprocess per current, with explicit --allow-* flags taken from its manifest
  ├─ Store: SQLite (node:sqlite, built into Deno; FTS5 and the session extension are available)
  ├─ Tide: reducer from new observations to item ops (the only LLM call on the hot path)
  ├─ Embeddings: local model, used by input-box matching
  └─ Improver: runs `claude -p` in a current's ext/ directory, then gates and promotes the result
```

On Linux there is no app: the CLI is the UI.

**The socket** is `<state>/tideline.sock` (mode 0600) and speaks the same line-delimited JSON-RPC as
currents (`daemon/server.ts`). Any client may read the line and act on items. A client that sends
`hello {client: "app"}` becomes the native bridge, and the daemon calls `native.capabilities` /
`native.call` back over that same connection. The CLI writes to SQLite directly rather than through
the socket. The daemon notices those commits by polling `PRAGMA data_version` and pushes
`items.changed`.

**Secrets over the socket are write-only.**

- `secrets.set` stores a secret that a manifest lists.
- If the value changed, it forgets that current's cursor, since a new token may belong to a
  different account. It then polls the current at once and answers `{ok, account, error}`.
- No method ever returns a secret.
- `status` says only whether each secret is set, plus the manifest's `setup` text (label, help,
  link, `importFrom: "gh"`) that the app uses to ask for it.
- Polls of one current are serialized in `Tideline.poll`, so this never interleaves with the
  scheduler.

**The app** (`app/`, SwiftPM, macOS 14+; `app/build.sh` builds the bundle):

- AppKit menu bar item, plus a non-activating `NSPanel` hosting SwiftUI. The global shortcut (⌃Space
  unless changed in Settings) goes through Carbon `RegisterEventHotKey`; Settings warns when macOS
  has the same shortcut turned on for itself (`CopySymbolicHotKeys`).
- It runs `deno run -A --frozen --config <bundle>/deno.json daemon/cli.ts daemon` with the bundled
  `deno` (the login shell's for `swift run`), and `PATH` from the login shell so `claude` is found.
- `daemon` exits with code 3 if another daemon owns the socket; the app then connects to that one
  instead.
- The Swift structs in `Models.swift` mirror `daemon/views.ts` by hand until codegen exists.
- **Scour the tides** (`Scour.swift`, `ScourView.swift`, `WindowCapture.swift`): a full-screen
  takeover, like Time Machine, opened from the panel's binoculars.
  - The frontmost windows slide into a sea at the bottom and bob there. Clicking one closes the
    overlay and brings that window back.
  - The line hangs above as a cloud: pan by dragging or with two fingers, pinch to zoom, search, and
    narrow by source or person. Picking an item shows where it came from (`item.context`), oldest
    first: each piece of evidence with the messages behind it (where, who, what), the tide that
    surfaced it and its notes, merges, and the user's decisions. Keep, Dismiss and Open sit below.
  - The windows are pictured with ScreenCaptureKit when Screen Recording is allowed; without it they
    float as app icons. The overlay never asks on its own, because the system prompt would sit under
    it. The pictures stay in memory for that one overlay: never on disk, never sent to the daemon.
  - The wash-out estimate on the card mirrors `daemon/fade.ts`; change them together.
  - Check its layout with
    `Tideline --snapshot-scour out.png [--select] [--search sam] [--progress 0.4]`.
- **Keeping scouring smooth** (it runs at the display's 120 Hz; keep it there):
  - The overlay goes up at once and the tide starts coming in while the windows are pictured. The
    water comes in first and the windows set off once it's nearly up. ScreenCaptureKit takes
    captures one at a time, about 35 ms each whatever their size, so the cap of 12 windows bounds
    that wait.
  - Meanwhile the cloud is laid out off the main thread, then drawn while all but invisible, along
    with the sky and search bar, so their first draw doesn't land mid-flight. The tide rises the
    rest of the way 0.1 s after the windows arrive, so the frame that uploads their pictures is one
    where nothing moves.
  - Everything that changes every frame (waves, windows) sits in one `drawingGroup()`, drawn by
    Metal. Left to Core Graphics, repainting the waves' gradients took most of each frame. Hover and
    click targets for the windows sit outside it.
  - Measure with `Tideline --scour-check [--items 60] [--seconds 3] [--repeat 2]`: it covers the
    screen with sample items (no daemon), closes itself, and reports capture time and frame pacing
    per phase. Measure release builds (`swift build -c release`); debug Swift is several times
    slower.

**Why this split:** macOS ties permissions (Accessibility, Screen Recording, Calendar, Contacts,
Microphone) to the signed app bundle, so all macOS native work happens in Swift and is offered over
RPC. Currents are TypeScript so the agent can rewrite them per install; Deno's permission flags
sandbox that agent-written code.

## Data model (three layers)

1. **observations**: append-only, deterministic, written by currents with no LLM involved.
   Deduplicated on `(source_ref, content_hash)`.
2. **people / identities**: an identity graph `identities(system, handle) → person_id`, seeded from
   Contacts. The LLM may _propose_ merges; the user confirms them.
3. **items**: derived state.
   - **Statuses:** `floating → kept → done | dismissed | washed_out`. An item merged into another is
     `washed_out` with `merged_into` set.
   - **Evidence:** each item links back to the observations it came from.
   - **People:** each item links to people through `item_people(item_id, person_id, role)`, where
     `role ∈ requester | stakeholder | waiting_on | should_tell`. When an item is done,
     `should_tell` triggers "tell X?".

Also keep:

- `actions`: an append-only log of the user's keep / dismiss / done / reopen decisions and
  person-merge confirmations. Each is written alongside the status change it causes.
- `tides`: a log of every run: inputs (`tide_inputs`), ops, rejected ops, cost and latency.
- `cursors`: one per current.

Dismissals per current are read from `actions`; the `dismissals` view exposes them.

**IDs:** every row has a globally unique ID (ULID), never an auto-increment integer, so two machines
can't both create "item 42". The short number the user types (`#42`) lives in the machine-local
`item_aliases` table.

Because items are derived from an event log, there must be a **replay** command that re-runs tides
over historical observations with a different prompt or model and scores the resulting items. Use it
to iterate on prompts.

## Sync (not in v1 or v2, but don't block it)

When multi-machine sync arrives it will use SQLite's **session extension** (changesets shipped
between daemons), not a third-party sync engine. It works because each table has exactly one writer:

| Data                                                  | Written by                                          | Syncs                                        |
| ----------------------------------------------------- | --------------------------------------------------- | -------------------------------------------- |
| observations                                          | currents on any machine                             | merged both ways (append-only, deduplicated) |
| actions                                               | either machine                                      | merged both ways (append-only)               |
| people, identities                                    | the tide machine, plus confirmed merges via actions | one way from the tide machine                |
| items, item_evidence, item_people, tides, tide_inputs | **only the tide machine**                           | one way from the tide machine                |
| cursors, item_aliases, schema_migrations              | local                                               | never                                        |

Only one machine runs tides, named by the `tide_machine` setting. If two machines ran tides over the
same observations, each LLM would invent its own item for the same thing, and no sync engine can fix
that.

## Current (plugin) contract

```
<data dir>/currents/<id>/
  manifest.json   # id, version, schedule, allowed net hosts, native capabilities, secrets (+ setup text for asking), urgent kinds, priority. User-approved; the agent must never edit it.
  core/           # first-party, read-only, replaced on app update
  ext/            # per-install, agent-writable, its own git repo
    index.ts
    NOTES.md      # what is unique about this user's setup; also passed to the tide as a hint
    channels.json # current-specific settings an agent may edit too, e.g. Slack's; seeded from the bundled ext-defaults/
  fixtures/       # recorded observations for replay tests
```

The types live in `sdk/current.ts`. Core's `poll` returns `{ observations, cursor, self? }`, where
`self` lists the user's own identities in that system (e.g. their GitHub login). Ext hooks
(`filter`, `enrich`, `extraPoll`, `hint`) are all optional.

Core calls each ext hook inside try/catch with a timeout. If a hook throws or times out, core falls
back to its own behaviour, so a broken ext never breaks a current.

The subprocess talks to the daemon over line-delimited JSON-RPC on stdio. It is spawned with:

- `--allow-net` set to the manifest's hosts
- `--allow-read` for its own directory
- no env, write or run access

The daemon answers `secrets.get` only for keys the manifest lists, and `native.call` only for
capabilities the manifest lists and the platform has.

## Tide (heartbeat)

- Runs every 5–10 minutes, **only if** there are observations no tide has consumed yet. Kinds a
  manifest lists as urgent (direct mention, review requested) trigger a run immediately.
- Input: the new observations, a compact view of open items (and recently closed ones), the people
  involved, and each current's `NOTES.md` hint. Items and observations are given short refs (`i3`,
  `o7`); the applier maps them back to ULIDs.
- **Code never reaches an LLM.**
  - `buildTideInput` runs every observation summary, payload string, piece of item evidence and hint
    through `redactCode` (`sdk/text.ts`). It replaces fenced blocks with
    `[code block, N
    lines]`.
  - Currents strip their own code formats too, such as Signal's monospace.
  - Any future LLM call (the input box, the improver's samples) must do the same.
- Output: a list of typed ops validated against `schemas/tide-ops.json`: `create`,
  `attach_evidence`, `merge`, `link_person`, `rescore`, `wash_out`, `suggest_tell`. Apply them in
  one transaction.
- The tide has **no tools**. It can only emit ops on the local database, which limits what a prompt
  injection hidden in someone's message can do. The applier narrows this further:
  - the tide can only `wash_out` or `merge` away **floating** items, never kept ones
  - for closed items it can only `attach_evidence`, which absorbs repeats of something the user
    already dismissed
- The model only sets an item's `importance`. Visibility and washing out are computed in code
  (`daemon/fade.ts`) from importance, recency, the amount of evidence, the people involved, and that
  current's dismiss rate.
- Put the LLM behind an interface with three backends:
  - **`claude -p`, using the user's existing Claude login:**
    `claude -p --restricted --strict-mcp-config --tools "" --system-prompt … --json-schema <schema> --output-format json`.
    Note that `--bare` never reads the OAuth login, so it is only used when `ANTHROPIC_API_KEY` is
    set.
  - **The Anthropic API directly:** cheaper and faster for this fixed-schema, high-frequency call.
  - **A fake backend for tests:** it groups observations by `sourceRef`.

## Input box

- Matching while the user types is **local only**:
  - dates parsed deterministically (chrono-node or similar)
  - people fuzzy-matched against identities
  - floating items found with SQLite FTS5 plus vectors from the daemon's embedding model
- On submit, one LLM call confirms the linking, e.g. "keeps item #42 and adds Zach as should_tell".
- The UI should feel like TextEdit: plain text first, with links resolved quietly in the background.

## Improver (self-improving currents)

1. **Triggers:**
   - repeated dismissals for one current
   - ext errors
   - a core update that changes the SDK types
   - a user request such as "also watch #incidents"
2. **Find Claude:** a .app or systemd unit does not inherit the shell's PATH, so resolve it with
   `$SHELL -lc 'command -v claude'`. If Claude is missing, turn the improver off; nothing else
   changes.
3. **Run Claude in `currents/<id>/ext/`:**
   `claude -p --permission-mode dontAsk --tools "Read,Edit,Write,Bash" --allowedTools "Bash(deno test:*)" --max-turns 20 --max-budget-usd 0.50 "<task + failing samples>"`
   Give it no network access and no shell beyond the test runner. The fixtures are real user
   messages, i.e. untrusted text.
4. **Gate:**
   - typecheck against `sdk/`
   - replay the fixtures; observations the user starred as "must surface" must still come through
   - run in shadow mode for N tides and diff the output against the live ext
5. **Promote:** commit to the ext git repo, show the diff in the UI, and allow one-click revert.

**Hard rule:** the agent may change what a current _notices_, never what it can _reach_. New hosts
or native capabilities require a manifest change that the user approves
(`tideline currents approve <id>`).

## Repo layout

```
tideline/
  app/        Swift: UI, NativeBridge, daemon supervisor (macOS)
  daemon/     Deno: scheduler, plugin host, store, tide, CLI
    host/       plugin host, sandboxed runner, manifest checks, install
    store/      SQLite store and migrations
    tide/       backends, prompt, op checking and applying
    native/     per-platform bridge
  sdk/        TS types for currents and the bridge
  schemas/    JSON Schemas (observation, tide ops, manifest), later codegen'd to Swift
  currents/   first-party cores: github, signal (macOS), slack (macOS), jmap (email), then discord, calendar, calls
  tests/      deno tests; tests/fixtures holds test currents
```

## Build order

1. **Thin slice, no UI:**
   - `sdk/` types and `schemas/`
   - the SQLite store with migrations
   - the plugin host
   - the GitHub current (notifications API)
   - the tide with the fake and `claude -p` backends
   - the CLI: `line`, `keep`, `tides`, …
2. **Make the tide measurable:**
   - record fixtures
   - `tideline replay` reporting a scorecard (must-surface recall, noise, cost, latency), not just a
     diff
   - the Anthropic API backend
3. **Swift app (macOS):** menu bar, input panel, the two-way bridge, a Signal current, a Slack
   current that reads Slack Desktop's cache and a bundled `deno` (done), then Keychain secrets and
   Swift types generated from the schemas.
4. **Input box matching:** FTS5 and embeddings.
5. **Improver.**
6. **Later:**
   - calendar and contacts
   - call transcription
   - hand-off to agents (keep `owner` separate from `delegate`, as Linear does)
   - sync (see above)
   - shared lists

## Non-goals for v1

- No sync or multi-user features. Still key everything on ULIDs and `person_id`, and keep
  `item_people` roles, so sync and sharing can be added without a migration.
- No local models for the tide. Frontier models only for now. (Local embedding models are fine.)
- No plugin marketplace.

## Open decisions

- Deno vs Bun for currents. Deno is the current choice, for its sandbox.
- Whether the tide defaults to `claude -p` or to the API. The `tides` table logs cost and latency to
  settle this.
- Slack beyond Slack Desktop's cache. On macOS the Slack current reads the cache, which needs no
  admin approval but only holds what the app has loaded, and whose format can change with a Slack
  update (`Tideline --slack-check` shows what it finds). The Slack API would cover unopened channels
  and Linux, but needs a token or an app the workspace approves.
- Model tiering: a cheap model for routine tides, a larger one for merges and re-scoring.
- Whether the Linux box is an always-on server (a natural tide machine) or a desktop.

## Prior art worth knowing

- **OpenClaw:** heartbeat with HEARTBEAT.md, silent `HEARTBEAT_OK`. The heartbeat is its biggest
  cost driver.
- **screenpipe:** pipes, i.e. markdown-defined scheduled agents.
- **LangChain:** "ambient agents" and the Agent Inbox.
- **Cortana Commitments:** commitment detection that was eventually switched off as noise.
- **ChatGPT Pulse, Google CC, Poke:** proactive digests.
- **Superlist:** turns Slack, Linear and GitHub items into tasks with one tap; parses
  natural-language dates.
- **Linear:** agent delegation that separates owner from delegate.
- **Dex, Clay:** person-centred reminders.
- **Height:** an autonomous PM tool that shut down in 2025.
- **Bradley Rhodes's Remembrance Agent / just-in-time information retrieval (MIT, 1996–2000):** the
  direct ancestor of the input box, i.e. unobtrusive, ignorable suggestions matched to what you are
  typing.
