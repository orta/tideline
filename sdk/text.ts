// Text rules shared by the daemon and currents.

/**
 * Code never goes to an LLM: pasted code is where tokens, keys and other people's source end up.
 * Fenced blocks (``` or ~~~, closed or running to the end) become a placeholder that says how much
 * was left out. Inline `code` stays: it's usually a name, and the sentence needs it.
 */
export function redactCode(text: string): string {
  return text.replace(/(```|~~~)[^\n]*?(?:\n([\s\S]*?))?(?:\1|$)/g, (_block, _fence, body) => {
    const lines = (body ?? "").split("\n").filter((l: string) => l.trim() !== "").length;
    return lines > 1 ? `[code block, ${lines} lines]` : "[code block]";
  });
}
