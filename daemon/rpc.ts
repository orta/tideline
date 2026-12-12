// Line-delimited JSON-RPC over a pair of byte streams. Used between the daemon and each current's
// sandboxed subprocess (over stdio). Either side can call the other, so a current can ask the
// daemon for a secret while the daemon is waiting on its poll.

import { TextLineStream } from "@std/streams";

interface Message {
  id?: number;
  method?: string;
  params?: unknown;
  result?: unknown;
  error?: { message: string };
}

type Handler = (params: unknown) => unknown | Promise<unknown>;

export class RpcError extends Error {}

export class LineRpc {
  #nextId = 1;
  #pending = new Map<number, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();
  #handlers = new Map<string, Handler>();
  #writer: WritableStreamDefaultWriter<Uint8Array>;
  #encoder = new TextEncoder();
  #closed = false;
  /** Resolves when the other side closes its end. */
  readonly closed: Promise<void>;

  constructor(readable: ReadableStream<Uint8Array>, writable: WritableStream<Uint8Array>) {
    this.#writer = writable.getWriter();
    this.closed = this.#readLoop(readable);
  }

  handle(method: string, fn: Handler): void {
    this.#handlers.set(method, fn);
  }

  call<T = unknown>(method: string, params?: unknown): Promise<T> {
    if (this.#closed) return Promise.reject(new RpcError(`connection closed (calling ${method})`));
    const id = this.#nextId++;
    return new Promise<T>((resolve, reject) => {
      this.#pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      this.#send({ id, method, params }).catch(reject);
    });
  }

  notify(method: string, params?: unknown): void {
    this.#send({ method, params }).catch(() => {});
  }

  async close(): Promise<void> {
    if (this.#closed) return;
    this.#closed = true;
    try {
      await this.#writer.close();
    } catch {
      // already closed by the other side
    }
  }

  async #send(msg: Message): Promise<void> {
    await this.#writer.write(this.#encoder.encode(JSON.stringify(msg) + "\n"));
  }

  async #readLoop(readable: ReadableStream<Uint8Array>): Promise<void> {
    const lines = readable.pipeThrough(new TextDecoderStream()).pipeThrough(new TextLineStream());
    try {
      for await (const line of lines) {
        if (!line.trim()) continue;
        let msg: Message;
        try {
          msg = JSON.parse(line);
        } catch {
          continue; // not ours; the runner routes stray output to stderr, but be tolerant
        }
        if (msg.method !== undefined) {
          this.#dispatch(msg);
        } else if (msg.id !== undefined) {
          const p = this.#pending.get(msg.id);
          if (!p) continue;
          this.#pending.delete(msg.id);
          if (msg.error) p.reject(new RpcError(msg.error.message));
          else p.resolve(msg.result);
        }
      }
    } catch {
      // stream errored: treat as closed
    } finally {
      this.#closed = true;
      for (const p of this.#pending.values()) p.reject(new RpcError("connection closed"));
      this.#pending.clear();
    }
  }

  async #dispatch(msg: Message): Promise<void> {
    const handler = this.#handlers.get(msg.method!);
    if (msg.id === undefined) {
      try {
        await handler?.(msg.params);
      } catch {
        // notifications have no one to report to
      }
      return;
    }
    try {
      if (!handler) throw new RpcError(`unknown method ${msg.method}`);
      const result = await handler(msg.params);
      await this.#send({ id: msg.id, result: result ?? null });
    } catch (e) {
      await this.#send({
        id: msg.id,
        error: { message: e instanceof Error ? e.message : String(e) },
      })
        .catch(() => {});
    }
  }
}
