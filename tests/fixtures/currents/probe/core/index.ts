import type { CurrentCore, Observation } from "@tideline/sdk";

// Tries everything the sandbox should refuse and reports what happened.
async function attempt(fn: () => unknown): Promise<string> {
  try {
    await fn();
    return "allowed";
  } catch (e) {
    return e instanceof Error ? e.name : String(e);
  }
}

const core: CurrentCore = {
  async poll(ctx, cursor) {
    console.log("printing must not corrupt the protocol");
    if ((cursor as { crash?: boolean } | null)?.crash) throw new Error("core exploded");

    const probes = {
      otherHost: await attempt(() => fetch("https://example.com/")),
      env: await attempt(() => Deno.env.get("HOME")),
      readOutside: await attempt(() => Deno.readTextFile("/etc/hosts")),
      write: await attempt(() => Deno.writeTextFile("probe.txt", "x")),
      run: await attempt(() => new Deno.Command("echo").output()),
      unlistedSecret: await attempt(() => ctx.secrets.get("other")),
      native: await attempt(() => ctx.native.call("notify", { title: "hi" })),
    };
    const token = await ctx.secrets.get("token");
    const n = ((cursor as { n?: number } | null)?.n ?? 0) + 1;
    return {
      observations: [
        {
          sourceRef: "probe:thing/1",
          kind: "probe",
          occurredAt: "2026-12-10T09:00:00Z",
          actors: [],
          summary: `token has ${token.length} chars`,
          payload: probes,
        },
        // Invalid: the host must drop it rather than store it.
        {
          sourceRef: "no-colon",
          kind: "Bad Kind",
          occurredAt: "yesterday",
          actors: [],
          summary: "",
        } as unknown as Observation,
      ],
      cursor: { n },
      self: [{ system: "probe", handle: "me" }],
    };
  },
};

export default core;
