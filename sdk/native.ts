// The native bridge: platform features offered to the daemon and, through it, to currents.
// On macOS the Swift app provides these over a Unix socket; on Linux a smaller set comes from
// desktop services. Secrets are not a capability: currents reach them through ctx.secrets.

export const NATIVE_CAPABILITIES = [
  "ax.readWindow",
  "calendar.events",
  "contacts.lookup",
  "audio.capture",
  "audio.transcribe",
  "notify",
  // New messages from the Signal Desktop chats the user chose in the app's Settings. macOS only;
  // the app holds Signal's key and enforces the choice of chats.
  "signal.messages",
  // Messages from Slack Desktop's local cache, in the workspaces the user turned on in the app's
  // Settings. macOS only; the app reads the cache and enforces the choice of workspaces.
  "slack.messages",
] as const;

export type NativeCapability = typeof NATIVE_CAPABILITIES[number];

export interface NativeBridge {
  /** What this platform (and this manifest) actually allows. */
  capabilities(): Promise<NativeCapability[]>;
  call<T = unknown>(method: NativeCapability, params?: unknown): Promise<T>;
}
