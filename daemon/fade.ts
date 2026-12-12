// How floating items fade. The model only sets importance; everything here is plain code, so
// fading is explainable and can be tuned without another model call.

import type { Item, Store } from "./store/store.ts";
import { clamp, hoursBetween } from "./util.ts";

/** Floating items below this visibility wash out. The app's wash-out estimate (WashOut in
 * app/Sources/Tideline/Scour.swift) repeats this and the half-life below; change them together. */
export const WASH_OUT_BELOW = 0.05;
const DISMISS_WINDOW_DAYS = 30;

export interface FadeFactors {
  importance: number;
  lastEvidenceAt: string;
  evidenceCount: number;
  /** Someone asked for this or is waiting on it. */
  hasRequester: boolean;
  /** The worst dismiss rate among the currents this item came from (0..1). */
  dismissRate: number;
}

/**
 * importance × recency × evidence × people × (1 − dismissals).
 * Half-life runs from 12h (importance 0) to 72h (importance 1), so an item of importance 0.5 with
 * no new evidence washes out after about six days, and a marginal one after a day or two.
 */
export function visibility(f: FadeFactors, now: Date): number {
  const halfLifeHours = 12 + 60 * f.importance;
  const recency = 0.5 ** (hoursBetween(f.lastEvidenceAt, now) / halfLifeHours);
  const evidence = 1 + 0.15 * Math.log2(Math.max(1, f.evidenceCount));
  const people = f.hasRequester ? 1.15 : 1;
  const dismissals = 1 - 0.5 * f.dismissRate;
  return clamp(f.importance * recency * evidence * people * dismissals, 0, 1);
}

export function factorsFor(store: Store, item: Item, rates: Map<string, number>): FadeFactors {
  return {
    importance: item.importance,
    lastEvidenceAt: item.lastEvidenceAt,
    evidenceCount: store.evidenceCount(item.id),
    hasRequester: store.itemPeople(item.id).some((p) =>
      p.role === "requester" || p.role === "waiting_on"
    ),
    dismissRate: Math.max(0, ...store.itemCurrents(item.id).map((c) => rates.get(c) ?? 0)),
  };
}

function dismissRates(store: Store, now: Date) {
  return store.dismissRates(
    new Date(now.getTime() - DISMISS_WINDOW_DAYS * 86_400_000).toISOString(),
  );
}

/** The floating items, most visible first. */
export function theLine(store: Store, now = new Date()): { item: Item; visibility: number }[] {
  const rates = dismissRates(store, now);
  return store.listItems(["floating"])
    .map((item) => ({ item, visibility: visibility(factorsFor(store, item, rates), now) }))
    .sort((a, b) => b.visibility - a.visibility);
}

/** Washes out floating items that have faded below the threshold. Run on the tide machine only. */
export function washOut(store: Store, now = new Date()): Item[] {
  const faded = theLine(store, now).filter((e) => e.visibility < WASH_OUT_BELOW).map((e) => e.item);
  store.tx(() => {
    for (const item of faded) store.setStatus(item.id, "washed_out", now);
  });
  return faded;
}
