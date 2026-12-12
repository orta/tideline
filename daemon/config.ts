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
