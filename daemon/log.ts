import type { Logger } from "@tideline/sdk";

const LEVELS = ["debug", "info", "warn", "error"] as const;

/** Logs to stderr, so stdout stays clean for command output. */
export function consoleLogger(minLevel: typeof LEVELS[number] = "info"): Logger {
  const min = LEVELS.indexOf(minLevel);
  const at = (level: typeof LEVELS[number]) => (msg: string, data?: unknown) => {
    if (LEVELS.indexOf(level) < min) return;
    const time = new Date().toISOString().slice(11, 19);
    const extra = data === undefined ? "" : ` ${JSON.stringify(data)}`;
    console.error(`${time} ${level.padEnd(5)} ${msg}${extra}`);
  };
  return { debug: at("debug"), info: at("info"), warn: at("warn"), error: at("error") };
}
