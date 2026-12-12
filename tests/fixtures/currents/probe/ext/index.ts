import type { CurrentExt } from "@tideline/sdk";

// A half-broken ext: filter throws (core keeps the observation), enrich works.
const ext: CurrentExt = {
  filter() {
    throw new Error("filter is broken");
  },
  enrich(o) {
    return Promise.resolve({ ...o, summary: `${o.summary} (enriched)` });
  },
};

export default ext;
