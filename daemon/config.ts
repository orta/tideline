import { isAbsolute, resolve } from "@std/path";
import { monotonicUlid } from "@std/ulid";
import type { Paths } from "./paths.ts";

export type TideBackendName = "auto" | "claude-cli" | "fake";

export interface Config {
  tide: {
    backend: TideBackendName;
    model: string;
    intervalMinutes: number;
    maxObservations: number;
    maxBudgetUsd: number;
    timeoutSeconds: number;
  };
  /** Absolute path to `claude`; found through the login shell when unset. */
  claudePath?: string;
  /**
   * Folders whose repositories the git current reads pushes from. This is reach, so it lives here
   * with the user's settings, not in the current's ext/, which an agent may edit.
   */
  git?: { folders?: string[] };
}

export const DEFAULT_CONFIG: Config = {
  tide: {
    backend: "auto",
    model: "sonnet",
    intervalMinutes: 7,
    maxObservations: 40,
    maxBudgetUsd: 0.5,
    timeoutSeconds: 180,
  },
};

export async function loadConfig(paths: Paths): Promise<Config> {
  let raw: Partial<Config> = {};
  try {
    raw = JSON.parse(await Deno.readTextFile(paths.configFile));
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) {
      throw new Error(`Could not read ${paths.configFile}: ${e}`);
    }
  }
  return { ...DEFAULT_CONFIG, ...raw, tide: { ...DEFAULT_CONFIG.tide, ...raw.tide } };
}

export async function writeDefaultConfig(paths: Paths): Promise<boolean> {
  try {
    await Deno.writeTextFile(paths.configFile, JSON.stringify(DEFAULT_CONFIG, null, 2) + "\n", {
      createNew: true,
    });
    return true;
  } catch (e) {
    if (e instanceof Deno.errors.AlreadyExists) return false;
    throw e;
  }
}

/** A machine's ID is local; it is never stored in the database, which may one day sync. */
export async function machineId(paths: Paths): Promise<string> {
  try {
    return (await Deno.readTextFile(paths.machineIdFile)).trim();
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) throw e;
  }
  const id = monotonicUlid();
  await Deno.writeTextFile(paths.machineIdFile, id + "\n");
  return id;
}

/**
 * The folders the git current may read, read fresh from config.json each time so a change from
 * the CLI or the app applies without restarting the daemon.
 */
export async function gitFolders(paths: Paths): Promise<string[]> {
  const config = await loadConfig(paths).catch(() => DEFAULT_CONFIG);
  return (config.git?.folders ?? []).filter((f) => typeof f === "string" && isAbsolute(f));
}

/**
 * Replaces the git folders in config.json, keeping everything else in it. Each must be an existing
 * folder; `~/` is expanded. Returns the folders as saved.
 */
export async function setGitFolders(
  paths: Paths,
  folders: string[],
  home = Deno.env.get("HOME"),
): Promise<string[]> {
  const saved: string[] = [];
  for (const raw of folders) {
    const f = raw.trim();
    if (!f) continue;
    const expanded = f === "~" || f.startsWith("~/") ? home ? home + f.slice(1) : null : resolve(f);
    if (!expanded || !isAbsolute(expanded)) throw new Error(`Not a folder: ${f}`);
    const path = expanded.length > 1 ? expanded.replace(/\/+$/, "") : expanded;
    const info = await Deno.stat(path).catch(() => null);
    if (!info?.isDirectory) throw new Error(`Not a folder: ${f}`);
    if (!saved.includes(path)) saved.push(path);
  }
  let raw: Record<string, unknown> = {};
  try {
    raw = JSON.parse(await Deno.readTextFile(paths.configFile));
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) {
      throw new Error(`Could not read ${paths.configFile}: ${e}`);
    }
  }
  const git = (raw.git && typeof raw.git === "object" ? raw.git : {}) as Record<string, unknown>;
  raw.git = { ...git, folders: saved };
  await Deno.writeTextFile(paths.configFile, JSON.stringify(raw, null, 2) + "\n");
  return saved;
}
