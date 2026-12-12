import type { TideBackend, TideRequest, TideResponse } from "./types.ts";

export interface ClaudeCliOptions {
  claudePath: string;
  model: string;
  /** An empty directory, so no project CLAUDE.md is picked up. */
  cwd: string;
  maxBudgetUsd: number;
  timeoutMs: number;
}

/**
 * Runs the tide through `claude -p` with no tools, no MCP servers and no settings files.
 *
 * `--bare` would be the leanest, but it never reads the OAuth login, so it's only used when
 * ANTHROPIC_API_KEY is set. Otherwise `--restricted` gives the same isolation from the user's
 * settings and hooks while still using their Claude login.
 */
export class ClaudeCliBackend implements TideBackend {
  readonly name = "claude-cli";

  constructor(private opts: ClaudeCliOptions) {}

  args(req: TideRequest): string[] {
    const hasApiKey = !!Deno.env.get("ANTHROPIC_API_KEY");
    return [
      "-p",
      hasApiKey ? "--bare" : "--restricted",
      "--strict-mcp-config",
      "--tools",
      "",
      "--disable-slash-commands",
      "--no-session-persistence",
      "--output-format",
      "json",
      "--model",
      this.opts.model,
      "--max-budget-usd",
      String(this.opts.maxBudgetUsd),
      "--system-prompt",
      req.system,
      "--json-schema",
      JSON.stringify(req.schema),
    ];
  }

  async run(req: TideRequest): Promise<TideResponse> {
    const child = new Deno.Command(this.opts.claudePath, {
      args: this.args(req),
      cwd: this.opts.cwd,
      stdin: "piped",
      stdout: "piped",
      stderr: "piped",
      signal: AbortSignal.timeout(this.opts.timeoutMs),
    }).spawn();

    const writer = child.stdin.getWriter();
    await writer.write(new TextEncoder().encode(req.prompt));
    await writer.close();

    const { code, stdout, stderr } = await child.output();
    const text = new TextDecoder().decode(stdout);
    let result: ClaudeResult;
    try {
      result = JSON.parse(text);
    } catch {
      const err = new TextDecoder().decode(stderr).trim();
      throw new Error(
        `claude exited ${code} without JSON output${err ? `: ${err.slice(0, 500)}` : ""}`,
      );
    }
    if (result.is_error || result.subtype !== "success") {
      throw new Error(
        `claude failed (${result.subtype ?? `exit ${code}`}): ${
          String(result.result ?? "").slice(0, 500)
        }`,
      );
    }
    if (result.structured_output === undefined) {
      throw new Error("claude returned no structured output");
    }
    const usage = result.usage ?? {};
    // The CLI also calls a small model for side tasks; the tide's model is the one that cost most.
    const model = Object.entries(result.modelUsage ?? {})
      .sort(([, a], [, b]) => (b.costUSD ?? 0) - (a.costUSD ?? 0))[0]?.[0];
    return {
      output: result.structured_output,
      model: model ?? this.opts.model,
      costUsd: result.total_cost_usd,
      inputTokens: (usage.input_tokens ?? 0) + (usage.cache_creation_input_tokens ?? 0) +
        (usage.cache_read_input_tokens ?? 0),
      outputTokens: usage.output_tokens,
    };
  }
}

interface ClaudeResult {
  subtype?: string;
  is_error?: boolean;
  result?: string;
  structured_output?: unknown;
  total_cost_usd?: number;
  usage?: {
    input_tokens?: number;
    output_tokens?: number;
    cache_creation_input_tokens?: number;
    cache_read_input_tokens?: number;
  };
  modelUsage?: Record<string, { costUSD?: number }>;
}

/**
 * A daemon started by launchd or systemd doesn't inherit the shell's PATH, so ask the user's
 * login shell where claude is.
 */
export async function findClaude(): Promise<string | null> {
  const shell = Deno.env.get("SHELL") || "/bin/sh";
  try {
    const { code, stdout } = await new Deno.Command(shell, {
      args: ["-lc", "command -v claude"],
      stdout: "piped",
      stderr: "null",
    }).output();
    const path = new TextDecoder().decode(stdout).trim().split("\n").at(-1);
    return code === 0 && path?.startsWith("/") ? path : null;
  } catch {
    return null;
  }
}
