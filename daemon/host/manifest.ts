import type { NativeCapability } from "@tideline/sdk";
import { describeErrors, validateManifest } from "../schemas.ts";

export interface Manifest {
  id: string;
  version: string;
  name: string;
  description?: string;
  schedule: { everyMinutes: number };
  net: string[];
  native: NativeCapability[];
  secrets: string[];
  /** How the app asks for each secret. Text only: it grants nothing, so approval ignores it. */
  setup?: Record<string, SecretSetup>;
  /** "low": a tide reads its observations after every other current's. Not a permission. */
  priority?: "normal" | "low";
  urgentKinds?: string[];
}

export interface SecretSetup {
  label: string;
  help?: string;
  /** Where to get one, e.g. GitHub's new-token page. */
  url?: string;
  /** A local login the app can borrow instead of asking: "gh" runs `gh auth token`. */
  importFrom?: "gh";
}

export function parseManifest(json: unknown, source: string): Manifest {
  if (!validateManifest(json)) {
    throw new Error(`Invalid manifest ${source}: ${describeErrors(validateManifest.errors)}`);
  }
  return json as unknown as Manifest;
}

export async function readManifest(path: string): Promise<Manifest> {
  return parseManifest(JSON.parse(await Deno.readTextFile(path)), path);
}

/**
 * Deno flags for a current's subprocess. Everything not listed here is denied: no env, no
 * writes, no subprocesses, no FFI, and network only to the manifest's hosts.
 */
export function permissionFlags(m: Manifest, readable: string[]): string[] {
  const flags = ["--no-prompt"];
  if (m.net.length > 0) flags.push(`--allow-net=${m.net.join(",")}`);
  for (const p of readable) {
    if (p.includes(",")) throw new Error(`Path cannot contain a comma: ${p}`);
  }
  flags.push(`--allow-read=${readable.join(",")}`);
  return flags;
}

/** What a newer manifest would add to what the current can reach. Empty means no approval needed. */
export function newPermissions(current: Manifest, next: Manifest): string[] {
  const added = (a: string[], b: string[]) => b.filter((x) => !a.includes(x));
  return [
    ...added(current.net, next.net).map((h) => `network: ${h}`),
    ...added(current.native, next.native).map((c) => `native: ${c}`),
    ...added(current.secrets, next.secrets).map((s) => `secret: ${s}`),
  ];
}
