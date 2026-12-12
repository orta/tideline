import type { Observation } from "@tideline/sdk";
import { Store } from "../daemon/store/store.ts";

export function memStore(): Store {
  return Store.open(":memory:");
}

let counter = 0;

export function obs(over: Partial<Observation> = {}): Observation {
  counter++;
  return {
    sourceRef: "github:pr/acme/app#1",
    kind: "review_requested",
    occurredAt: new Date(Date.UTC(2026, 11, 10, 9, 0, counter)).toISOString(),
    actors: [{ system: "github", handle: "zach" }],
    summary: `review_requested: Retry logic (acme/app#1) ${counter}`,
    payload: { n: counter },
    ...over,
  };
}

export const NOW = new Date(Date.UTC(2026, 11, 10, 12, 0, 0));
