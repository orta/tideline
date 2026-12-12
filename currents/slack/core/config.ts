// ext/channels.json: which Slack conversations this install reads. The app's Settings writes it,
// and so may Claude, since it changes only what the current notices. What it can reach is the set
// of workspaces turned on in Settings, which the app enforces whatever this file says.

/** One conversation: an id, a name ("#incidents", or "@sam" for a DM), or both. */
export interface ChannelEntry {
  id?: string;
  name?: string;
  /** Matters most: the tide treats requests and plans here as important. */
  star?: boolean;
}

export interface WorkspaceEntry {
  /** For people and Claude reading the file; matching uses the key. */
  name?: string;
  channels?: (ChannelEntry | string)[];
  /** Every DM and group DM in the workspace. */
  directMessages?: boolean;
}

export interface ChannelsFile {
  about?: string;
  /** Keyed by team id, or by the workspace's name or domain. */
  workspaces?: Record<string, WorkspaceEntry>;
}

/** What the current asks the app for, per workspace key. */
export type Want = Record<string, { channels: ChannelEntry[]; directMessages: boolean }>;

const ID = /^[CGD][A-Z0-9]{6,}$/;

function entry(e: ChannelEntry | string): ChannelEntry | null {
  if (typeof e === "string") {
    const s = e.trim();
    if (!s) return null;
    return ID.test(s) ? { id: s } : { name: s };
  }
  if (!e || typeof e !== "object") return null;
  const id = typeof e.id === "string" && e.id.trim() ? e.id.trim() : undefined;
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
  for (const [key, ws] of Object.entries(file.workspaces ?? {})) {
    if (!ws || typeof ws !== "object") continue;
    const channels = (Array.isArray(ws.channels) ? ws.channels : [])
      .map(entry)
      .filter((e): e is ChannelEntry => e !== null);
    const directMessages = ws.directMessages === true;
    if (channels.length > 0 || directMessages) want[key] = { channels, directMessages };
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
