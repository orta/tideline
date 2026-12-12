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

/**
 * Native features offered by whichever app is connected to the daemon's socket: on macOS, the
 * Swift menu bar app. With no app connected it behaves like NullBridge, so currents that need a
 * capability show as unavailable until the app is running.
 */
export class AppBridge implements NativeBridge {
  #app: LineRpc | null = null;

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
    if (!this.#app) return [];
    try {
      return await this.#app.call<NativeCapability[]>("native.capabilities");
    } catch {
      return [];
    }
  }

  call<T>(method: NativeCapability, params?: unknown): Promise<T> {
    if (!this.#app) {
      return Promise.reject(new Error(`${method} needs the Tideline app, which isn't connected`));
    }
    return this.#app.call<T>("native.call", { method, params });
  }
}
