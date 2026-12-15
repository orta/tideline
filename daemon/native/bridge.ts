import type { NativeBridge, NativeCapability } from "@tideline/sdk";
import type { LineRpc } from "../rpc.ts";

/** A platform with no native features: Linux today, and any CLI process. */
export class NullBridge implements NativeBridge {
  constructor(private platform: string = Deno.build.os) {}

  capabilities(): Promise<NativeCapability[]> {
    return Promise.resolve([]);
  }

  call<T>(method: NativeCapability): Promise<T> {
    return Promise.reject(new Error(`${method} is not available on ${this.platform}`));
  }
}

/** A capability the daemon serves itself, on every platform. */
export type LocalCapability = (params: unknown) => Promise<unknown>;

/**
 * Native features offered by whichever app is connected to the daemon's socket (on macOS, the
 * Swift menu bar app), plus the few the daemon serves itself on every platform, such as
 * git.pushes. With no app connected only those remain, so currents that need the app show as
 * unavailable until it's running.
 */
export class AppBridge implements NativeBridge {
  #app: LineRpc | null = null;

  constructor(private local: Partial<Record<NativeCapability, LocalCapability>> = {}) {}

  attach(rpc: LineRpc): void {
    this.#app = rpc;
  }

  detach(rpc: LineRpc): void {
    if (this.#app === rpc) this.#app = null;
  }

  get connected(): boolean {
    return this.#app !== null;
  }

  async capabilities(): Promise<NativeCapability[]> {
    const local = Object.keys(this.local) as NativeCapability[];
    if (!this.#app) return local;
    try {
      const app = await this.#app.call<NativeCapability[]>("native.capabilities");
      return [...local, ...app.filter((c) => !local.includes(c))];
    } catch {
      return local;
    }
  }

  call<T>(method: NativeCapability, params?: unknown): Promise<T> {
    const local = this.local[method];
    if (local) return local(params) as Promise<T>;
    if (!this.#app) {
      return Promise.reject(new Error(`${method} needs the Tideline app, which isn't connected`));
    }
    return this.#app.call<T>("native.call", { method, params });
  }
}
