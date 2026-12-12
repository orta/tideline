import type { CurrentCore } from "@tideline/sdk";

// Accepts tokens like "good-ana" and is then "ana". Like the GitHub core, it caches who it is in
// its cursor, so a new token only shows a new account if the daemon starts it over.
const core: CurrentCore = {
  async poll(ctx, cursor) {
    const token = await ctx.secrets.get("token");
    const c = (cursor ?? {}) as { me?: string; polls?: number };
    if (!token.startsWith("good-")) throw new Error("401 Bad credentials");
    const me = c.me ?? token.slice("good-".length);
    return {
      observations: [],
      cursor: { me, polls: (c.polls ?? 0) + 1 },
      self: [{ system: "login", handle: me }],
    };
  },
};

export default core;
