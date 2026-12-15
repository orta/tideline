// ext/channels.json: which Discord channels this install reads. The app's Settings writes it, and
// so may Claude, since it changes only what the current notices. What it can reach is the set of
// servers turned on in Settings, which the app enforces whatever this file says.

/** One channel: an id, a name ("#general", or "@sam" for a DM), or both. */
export interface ChannelEntry {
  id?: string;
  name?: string;
  /** Matters most: the tide treats requests and plans here as important. */
  star?: boolean;
}

export interface ServerEntry {
  /** For people and Claude reading the file; matching uses the key. */
  name?: string;
  channels?: (ChannelEntry | string)[];
  /** Every channel Discord has loaded in the server; for "@me", every DM. */
  all?: boolean;
}

export interface ChannelsFile {
  about?: string;
  /** Keyed by guild id or server name, with "@me" for direct messages. */
  servers?: Record<string, ServerEntry>;
}

/** What the current asks the app for, per server key. */
export type Want = Record<string, { channels: ChannelEntry[]; all: boolean }>;

const ID = /^\d{15,21}$/;

function entry(e: ChannelEntry | string): ChannelEntry | null {
  if (typeof e === "string") {
    const s = e.trim();
    if (!s) return null;
    return ID.test(s) ? { id: s } : { name: s };
  }
  if (!e || typeof e !== "object") return null;
  const id = typeof e.id === "string" && ID.test(e.id.trim()) ? e.id.trim() : undefined;
  const name = typeof e.name === "string" && e.name.trim() ? e.name.trim() : undefined;
  if (!id && !name) return null;
  return {
    ...(id ? { id } : {}),
    ...(name ? { name } : {}),
    ...(e.star === true ? { star: true } : {}),
  };
}

/** The file as the bridge request. Anything malformed is skipped, not fatal: Claude edits it. */
export function toWant(file: ChannelsFile): Want {
  const want: Want = {};
  for (const [key, server] of Object.entries(file.servers ?? {})) {
    if (!server || typeof server !== "object") continue;
    const channels = (Array.isArray(server.channels) ? server.channels : [])
      .map(entry)
      .filter((e): e is ChannelEntry => e !== null);
    const all = server.all === true;
    if (channels.length > 0 || all) want[key] = { channels, all };
  }
  return want;
}

/** Reads the file; a missing one means nothing is chosen yet. */
export async function readChannelsFile(url: URL): Promise<ChannelsFile> {
  let text: string;
  try {
    text = await Deno.readTextFile(url);
  } catch (e) {
    if (e instanceof Deno.errors.NotFound) return {};
    throw e;
  }
  try {
    const json = JSON.parse(text);
    return json && typeof json === "object" ? json as ChannelsFile : {};
  } catch (e) {
    throw new Error(`ext/channels.json isn't valid JSON: ${(e as Error).message}`);
  }
}
