import { join, resolve } from "@std/path";

export interface Paths {
  data: string; // database, installed currents
  config: string; // config.json, secrets fallback
  state: string; // logs, scratch dirs
  db: string;
  currents: string;
  configFile: string;
  secretsFile: string;
  machineIdFile: string;
  /** An empty directory `claude -p` runs in, so no project CLAUDE.md is picked up. */
  tideWorkDir: string;
  /** The daemon's Unix socket. The macOS app computes the same path; keep them in step. */
  socket: string;
}

interface Env {
  get(key: string): string | undefined;
}

/**
 * macOS keeps everything under Application Support; Linux follows XDG.
 * TIDELINE_HOME overrides both (tests, dev, running two instances side by side).
 */
export function resolvePaths(env: Env = Deno.env, os: string = Deno.build.os): Paths {
  const override = env.get("TIDELINE_HOME");
  const home = env.get("HOME");
  let data: string, config: string, state: string;

  if (override) {
    // Absolute, because the daemon changes directory once it starts.
    data = config = state = resolve(override);
  } else if (!home) {
    throw new Error("HOME is not set; set TIDELINE_HOME to choose where Tideline keeps its data");
  } else if (os === "darwin") {
    data = config = state = join(home, "Library", "Application Support", "Tideline");
  } else if (os === "linux") {
    data = join(env.get("XDG_DATA_HOME") || join(home, ".local", "share"), "tideline");
    config = join(env.get("XDG_CONFIG_HOME") || join(home, ".config"), "tideline");
    state = join(env.get("XDG_STATE_HOME") || join(home, ".local", "state"), "tideline");
  } else {
    throw new Error(`Tideline runs on macOS and Linux, not ${os}`);
  }

  for (const p of [data, config, state]) {
    // These paths end up inside --allow-read=a,b flags, where a comma would split them.
    if (p.includes(",")) throw new Error(`Tideline paths cannot contain commas: ${p}`);
  }

  return {
    data,
    config,
    state,
    db: join(data, "tideline.db"),
    currents: join(data, "currents"),
    configFile: join(config, "config.json"),
    secretsFile: join(config, "secrets.json"),
    machineIdFile: join(data, "machine-id"),
    tideWorkDir: join(state, "tide-cwd"),
    socket: join(state, "tideline.sock"),
  };
}

export async function ensureDirs(paths: Paths): Promise<void> {
  for (const dir of [paths.data, paths.config, paths.state, paths.currents, paths.tideWorkDir]) {
    await Deno.mkdir(dir, { recursive: true });
  }
  // The database, secrets and socket are the user's alone.
  for (const dir of new Set([paths.data, paths.config, paths.state])) {
    await Deno.chmod(dir, 0o700);
  }
}
