import { copy, exists } from "@std/fs";
import { fromFileUrl, join } from "@std/path";
import type { Paths } from "../paths.ts";
import { type Manifest, newPermissions, readManifest } from "./manifest.ts";

export interface InstalledCurrent {
  id: string;
  dir: string;
  manifest: Manifest;
}

export interface InstallReport {
  id: string;
  action: "installed" | "updated" | "needs-approval";
  /** For needs-approval: what the new manifest would add. */
  changes?: string[];
}

/** The first-party currents shipped with this checkout (or app bundle). */
export const BUNDLED_CURRENTS = fromFileUrl(new URL("../../currents/", import.meta.url));

export async function listInstalled(paths: Paths): Promise<InstalledCurrent[]> {
  const out: InstalledCurrent[] = [];
  try {
    for await (const entry of Deno.readDir(paths.currents)) {
      if (!entry.isDirectory) continue;
      const dir = join(paths.currents, entry.name);
      const manifest = await readManifest(join(dir, "manifest.json"));
      if (manifest.id !== entry.name) {
        throw new Error(`${dir}: manifest id "${manifest.id}" doesn't match its directory`);
      }
      out.push({ id: manifest.id, dir, manifest });
    }
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) throw e;
  }
  return out.sort((a, b) => a.id.localeCompare(b.id));
}

/**
 * Installs or updates every bundled current. core/ is always replaced. The manifest is only
 * replaced when the new one asks for nothing more; otherwise the user approves it first.
 * ext/ and fixtures/ belong to this install and are never touched after creation.
 */
export async function installBundled(
  paths: Paths,
  bundledDir = BUNDLED_CURRENTS,
): Promise<InstallReport[]> {
  const reports: InstallReport[] = [];
  for await (const entry of Deno.readDir(bundledDir)) {
    if (!entry.isDirectory) continue;
    const src = join(bundledDir, entry.name);
    const next = await readManifest(join(src, "manifest.json"));
    const dest = join(paths.currents, next.id);
    const destManifest = join(dest, "manifest.json");
    const isNew = !(await exists(destManifest));

    await Deno.mkdir(dest, { recursive: true });
    await Deno.remove(join(dest, "core"), { recursive: true }).catch(() => {});
    await copy(join(src, "core"), join(dest, "core"));
    await scaffoldExt(dest, next, join(src, "ext-defaults"));
    await Deno.mkdir(join(dest, "fixtures"), { recursive: true });

    if (isNew) {
      await Deno.copyFile(join(src, "manifest.json"), destManifest);
      reports.push({ id: next.id, action: "installed" });
      continue;
    }
    const changes = newPermissions(await readManifest(destManifest), next);
    if (changes.length > 0) {
      reports.push({ id: next.id, action: "needs-approval", changes });
    } else {
      await Deno.copyFile(join(src, "manifest.json"), destManifest);
      reports.push({ id: next.id, action: "updated" });
    }
  }
  return reports.sort((a, b) => a.id.localeCompare(b.id));
}

/** Accepts a bundled manifest that asks for more than the installed one. */
export async function approveManifest(
  paths: Paths,
  id: string,
  bundledDir = BUNDLED_CURRENTS,
): Promise<string[]> {
  const src = join(bundledDir, id, "manifest.json");
  const dest = join(paths.currents, id, "manifest.json");
  const changes = newPermissions(await readManifest(dest), await readManifest(src));
  await Deno.copyFile(src, dest);
  return changes;
}

/**
 * Creates ext/ files that don't exist yet: the generic index.ts and NOTES.md, plus anything in
 * the bundled current's ext-defaults/ (e.g. Slack's channels.json). Existing files are the
 * install's own and are never replaced.
 */
async function scaffoldExt(dest: string, m: Manifest, defaults: string): Promise<void> {
  const ext = join(dest, "ext");
  await Deno.mkdir(ext, { recursive: true });
  const write = async (name: string, text: string) => {
    try {
      await Deno.writeTextFile(join(ext, name), text, { createNew: true });
    } catch (e) {
      if (!(e instanceof Deno.errors.AlreadyExists)) throw e;
    }
  };
  try {
    for await (const entry of Deno.readDir(defaults)) {
      if (entry.isFile) {
        await write(entry.name, await Deno.readTextFile(join(defaults, entry.name)));
      }
    }
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) throw e;
  }
  await write(
    "index.ts",
    `// Per-install extension for the ${m.name} current. Core never changes this file; the improver may.
// Every hook is optional, and if one throws or times out core carries on without it.
import type { CurrentExt } from "@tideline/sdk";

const ext: CurrentExt = {};

export default ext;
`,
  );
  await write(
    "NOTES.md",
    `# ${m.name}: notes for this install

What is unusual about this user's setup. The tide reads this as a hint, so keep it short.
`,
  );
}
