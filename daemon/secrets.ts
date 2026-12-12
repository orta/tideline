import { dirname } from "@std/path";

export interface SecretStore {
  get(currentId: string, key: string): Promise<string | undefined>;
  set(currentId: string, key: string, value: string): Promise<void>;
}

/** TIDELINE_SECRET_GITHUB_TOKEN for (github, token). Checked before any stored value. */
export function secretEnvName(currentId: string, key: string): string {
  return `TIDELINE_SECRET_${currentId}_${key}`.toUpperCase().replace(/[^A-Z0-9_]/g, "_");
}

/**
 * A JSON file readable only by the user. This is the headless-Linux fallback from the spec, and
 * the stand-in on macOS until the Swift app offers Keychain over the bridge (milestone 3).
 */
export class FileSecretStore implements SecretStore {
  constructor(
    private path: string,
    private env: { get(k: string): string | undefined } = Deno.env,
  ) {}

  async get(currentId: string, key: string): Promise<string | undefined> {
    const fromEnv = this.env.get(secretEnvName(currentId, key));
    if (fromEnv) return fromEnv;
    return (await this.#read())[currentId]?.[key];
  }

  async set(currentId: string, key: string, value: string): Promise<void> {
    const all = await this.#read();
    all[currentId] = { ...all[currentId], [key]: value };
    await Deno.mkdir(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.tmp`;
    await Deno.writeTextFile(tmp, JSON.stringify(all, null, 2) + "\n", { mode: 0o600 });
    await Deno.chmod(tmp, 0o600);
    await Deno.rename(tmp, this.path);
  }

  async #read(): Promise<Record<string, Record<string, string>>> {
    try {
      return JSON.parse(await Deno.readTextFile(this.path));
    } catch (e) {
      if (e instanceof Deno.errors.NotFound) return {};
      throw e;
    }
  }
}

export class MemorySecretStore implements SecretStore {
  #values = new Map<string, string>();

  get(currentId: string, key: string): Promise<string | undefined> {
    return Promise.resolve(this.#values.get(`${currentId}/${key}`));
  }

  set(currentId: string, key: string, value: string): Promise<void> {
    this.#values.set(`${currentId}/${key}`, value);
    return Promise.resolve();
  }
}
