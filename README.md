# Tideline

A TODO list that fills itself. A background daemon watches your sources (GitHub for now; Slack,
calendar and calls later), and an LLM pass called the _tide_ (a `claude -p` call) turns what it sees
into floating items on _the line_. You keep what matters; the rest fades and washes out on its own.

The design is in [CLAUDE.md](CLAUDE.md). So far it has:

- the daemon, the CLI and the GitHub current, which run on macOS and Linux
- an email current for Fastmail (JMAP), which reads mail a person wrote and ranks below the rest
- a menu bar app for macOS

## Try it

Needs [Deno](https://deno.com) 2.2+, and [Claude Code](https://claude.com/claude-code) for the tide.

Each tide runs `claude -p` on your existing Claude login. It runs with no tools and no MCP servers,
and ignores your settings files and hooks. The model can only return JSON ops, which Tideline checks
before applying. If `ANTHROPIC_API_KEY` is set, it uses `--bare` with that key instead. Without
`claude` on your login shell's PATH, it falls back to a fake tide that makes one item per thread.

Code never goes to Claude. Fenced code blocks (`` ``` `` or `~~~`) in anything a current reads are
replaced with a placeholder such as `[code block, 12 lines]` before a tide sees it.

```sh
deno task tideline init
gh auth token | deno task tideline secret set github token
deno task tideline secret set jmap token   # optional, for email: paste a read-only Fastmail token, then Ctrl-D
deno task tideline poll          # fetch the last two days of GitHub notifications (and email)
deno task tideline tide          # reconcile them into items (repeat to work through a backlog)
deno task tideline line          # what's floating, most visible first
deno task tideline show 3
deno task tideline keep 3        # or dismiss / done / reopen
```

`deno task tideline daemon` does this on a schedule:

- polls each current on its own schedule (GitHub every 5 minutes)
- runs a tide every 7 minutes when there's something new, and straight away for review requests and
  mentions
- washes out items that have faded

`deno task tideline tides` shows each tide's cost and latency, and `tideline help` lists every
command.

## Where things live

- **macOS:** `~/Library/Application Support/Tideline/`
- **Linux:**
  - data in `~/.local/share/tideline/`
  - `config.json` and `secrets.json` in `~/.config/tideline/`
  - state in `~/.local/state/tideline/`
- **Anywhere:** set `TIDELINE_HOME` to keep everything in one folder, e.g. a second instance for
  testing.

Secrets are kept in a file only you can read (mode 0600) until the macOS Keychain and the Linux
Secret Service are wired up. That includes tokens entered in the app. A
`TIDELINE_SECRET_<CURRENT>_<KEY>` environment variable (e.g. `TIDELINE_SECRET_GITHUB_TOKEN`) takes
precedence.

`config.json`:

```json
{
  "tide": {
    "backend": "auto",
    "model": "sonnet",
    "intervalMinutes": 7,
    "maxObservations": 40,
    "maxBudgetUsd": 0.5,
    "timeoutSeconds": 180
  }
}
```

`backend` is `auto` (Claude if found, otherwise fake), `claude-cli` or `fake`.

## Running the daemon on Linux

`~/.config/systemd/user/tideline.service`:

```ini
[Unit]
Description=Tideline daemon

[Service]
WorkingDirectory=%h/dev/tideline
ExecStart=%h/.deno/bin/deno run -A daemon/cli.ts daemon
Restart=on-failure

[Install]
WantedBy=default.target
```

Then `systemctl --user enable --now tideline`. Add `loginctl enable-linger $USER` if it should keep
running while you're logged out.

## The macOS app

```sh
app/build.sh              # builds app/build/Tideline.app (add --debug for a debug build)
open app/build/Tideline.app
```

Needs Xcode's Swift toolchain (Swift 5.10+) and macOS 14.

On first launch the daemon creates the data folder and installs the GitHub current, and the app
opens **Settings** so you can connect GitHub. You can either:

- click **Use GitHub CLI Login** if you use `gh`, or
- paste a classic token with the `notifications` and `repo` scopes. The link next to the field
  creates one with those scopes ticked.

The daemon checks the token against GitHub straight away and shows which account it belongs to.
Until GitHub is connected, the panel shows a **Set Up…** row. Settings is also in the gear menu
(⌘,).

The app lives in the menu bar. Click the waves icon or press **⌃Space** from anywhere to open the
panel (change the shortcut in Settings):

- Type to filter the line. Press Return to add what you typed as a kept item.
- Click an item to open it on GitHub. Hover to keep or dismiss it. Click a kept item's circle to
  mark it done. Right-click for the same actions plus copy link.
- The footer shows the last tide, how many observations are waiting and the past day's spend. The ↻
  button polls and runs a tide now.
- The gear menu opens Settings, turns on Open at Login, and opens the data folder, the daemon log
  and Accessibility settings.

Running the daemon:

- The app starts the daemon itself and restarts it if it crashes.
- It runs the daemon and currents on its own Deno (2.7.11, inside the bundle), so it doesn't matter
  which Deno you have, or whether you have one. `app/build.sh` downloads it once into `app/.cache/`
  and refuses it unless the checksum and Deno Land's signature match.
- It finds `claude` through your login shell's PATH, because apps don't inherit it.
- The daemon runs from the data folder, not the bundle, so rebuilding the app under a running copy
  doesn't break it. Quit and reopen to pick up a new build.
- If a daemon is already running (`deno task tideline daemon` in a terminal, say), the app connects
  to that one and leaves it alone.
- Quitting the app stops the daemon it started.
- The daemon's log is `~/Library/Logs/Tideline/daemon.log`.

The bundle carries a copy of `daemon/`, `sdk/`, `schemas/` and `currents/`, so rebuild it after
changing them. To run the app against a checkout instead, set `TIDELINE_DAEMON_ROOT` to the repo.
`open --env TIDELINE_HOME=/some/dir app/build/Tideline.app` points the app and its daemon at a test
data folder.

The build is ad-hoc signed. That is enough for macOS to remember the Accessibility and notification
permissions for that build; sharing it with others would need a Developer ID and notarization.

To check layouts without running the app, render them with sample data:

```sh
app/.build/debug/Tideline --snapshot panel.png [--dark] [--setup]
app/.build/debug/Tideline --snapshot-settings settings.png [--dark] [--connected] [--slack]
```

## Signal (macOS)

On a Mac with Signal Desktop, Tideline can read the Signal chats you choose.

1. In Settings, under Signal, click **Choose Chats…**.
2. macOS asks whether Tideline may use "Signal Safe Storage" from your Keychain. That is the
   password that protects Signal's database key. Choose **Always Allow**, or it asks at every
   launch. Because the build is ad-hoc signed, it also asks again after each rebuild.
3. Tick the chats to read. The app hands over messages from those chats only.
4. Star (★) the ones that matter most, such as your partner's. The tide then treats any request,
   question or plan there as important.

Every 2 minutes, new messages become one observation per chat, holding the latest few.

Some things are never kept:

- disappearing, view-once and deleted messages
- stories and replies to them

Spoilers, code (Signal's monospace) and phone numbers are left out. Messages from the chosen chats
are stored in Tideline's database and read by Claude during tides.

Reading Signal needs the app. In the CLI and on Linux, the Signal current shows as unavailable.

`app/build/Tideline.app/Contents/MacOS/Tideline --signal-check` unlocks the database and prints its
shape: tables, columns, counts and JSON key names, never message text. Use it when a Signal update
breaks the current.

## Slack (macOS)

On a Mac with Slack Desktop, Tideline reads Slack's own cache: no token, no Slack app to install in
the workspace, no network.

1. In Settings, under Slack, click **Choose…**. macOS may ask whether Tideline can access data from
   other apps; that is Slack's cache.
2. Tick the workspaces Tideline may read. The app hands over messages from those workspaces only.
3. In each one, tick the conversations to read, or click **Select Channels I've Talked In This
   Week** to choose every channel and DM where you've posted in the last 7 days. **All direct
   messages** reads every DM and group DM.
4. Star (★) the ones that matter most.

Every 2 minutes, new messages become one observation per conversation and one per thread, holding
the latest few. Joins, topic changes and other notices are skipped, and code blocks are left out.
Messages from the chosen conversations are stored in Tideline's database and read by Claude during
tides.

The conversations live in a file you (or Claude) can edit:
`~/Library/Application Support/Tideline/currents/slack/ext/channels.json` (**Show in Finder** in
Settings).

```json
{
  "workspaces": {
    "T0123ABCD": {
      "name": "Acme",
      "channels": [
        { "id": "C0123ABCD", "name": "#eng", "star": true },
        { "name": "#incidents" },
        { "name": "@Sam Jones" }
      ],
      "directMessages": true
    }
  }
}
```

A name is enough: the app matches `#channel` and `@person` (handle, display name or real name). The
file only picks conversations inside the workspaces turned on in Settings; listing another workspace
there reads nothing.

The cache holds what Slack has loaded: recent messages in channels you open. A channel you never
look at may have nothing in it to read.

`app/build/Tideline.app/Contents/MacOS/Tideline --slack-check` prints what Tideline finds in the
cache, as counts and key names, never names or message text. Use it when a Slack update breaks the
current. `Tideline --native slack.messages '<json params>'` prints what a current would get from the
bridge, honouring the choices in Settings.

## Development

```sh
deno task test    # includes a sandbox test: a current that tries to escape its permissions
deno task check
cd app && swift build
```
