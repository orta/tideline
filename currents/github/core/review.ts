// Automated PR reviews (Claude's GitHub app and other bots) write long comments: a status line,
// what they read, then findings under severity headings. Only critical findings are worth a to-do,
// so the current pulls those out for the tide instead of leaving them past the body's cut-off.

export interface BotReview {
  /** The critical findings, or null when the review says there are none or has no such section. */
  critical: string | null;
}

const CRITICAL_LIMIT = 600;

/** "**Claude finished @orta's task in 2m 9s** —— [View job](…)" and the rule under it. */
const CLAUDE_STATUS = /^\s*\*\*Claude [^*\n]*\*\*[^\n]*\n(?:[ \t]*\n)*(?:[ \t]*-{3,}[ \t]*\n)?/;

/** A heading or bold label that opens a severity section, e.g. "#### Critical issues". */
const SEVERITY =
  /^[^\p{L}\p{N}]*(critical|blocking|blockers?|security|must fix|important|major|should fix|minor|suggestions?|nits?|optional)\b/iu;

/** A section that says it found nothing: "None found.", "No critical issues." */
const NONE =
  /^(?:none\b|nothing\b|n\/a\b|no\s+(?:\w+\s+){0,2}(?:issues?|findings?|problems?|bugs?|concerns?|blockers?)\b)/i;

/** The comment without Claude's status line, which @-mentions the user but asks nothing. */
export function stripBotStatus(body: string): string {
  return body.replace(CLAUDE_STATUS, "");
}

/**
 * The review's findings, when `author` is a bot and the comment is laid out by severity. Null for
 * anything else, so ordinary comments (and a bot's progress updates) are read as before.
 */
export function readBotReview(author: string | null | undefined, body: string): BotReview | null {
  if (!author || !/\[bot\]$/i.test(author)) return null;
  const sections = severitySections(stripBotStatus(body));
  if (sections.length === 0) return null;
  const critical = sections
    .filter((s) => s.severity === "critical")
    .map((s) => s.text)
    .filter((t) => t && !NONE.test(t.replace(/^[-*\d.)\s]+/, "")))
    .join(" ");
  return {
    critical: critical
      ? critical.length > CRITICAL_LIMIT ? critical.slice(0, CRITICAL_LIMIT) + "…" : critical
      : null,
  };
}

type Severity = "critical" | "important" | "minor";

function severityOf(label: string): Severity | null {
  const m = label.match(SEVERITY);
  if (!m) return null;
  const word = m[1].toLowerCase();
  if (/^(critical|blocking|blocker|security|must fix)/.test(word)) return "critical";
  if (/^(important|major|should fix)/.test(word)) return "important";
  return "minor";
}

/**
 * Splits the review at its severity headings. A Markdown heading or a `---` rule ends a section;
 * a bold line starts one only when it names a severity ("**Critical issues:** none."), since bold
 * lines inside a section are usually the findings themselves.
 */
function severitySections(body: string): { severity: Severity; text: string }[] {
  const sections: { severity: Severity; lines: string[] }[] = [];
  let open: { severity: Severity; lines: string[] } | null = null;
  for (const line of body.split("\n")) {
    const heading = line.match(/^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$/);
    const bold = heading ? null : line.match(/^\s*\*\*([^*\n]+?):?\*\*:?\s*(.*)$/);
    if (heading || /^\s*-{3,}\s*$/.test(line)) {
      const severity = heading ? severityOf(heading[1]) : null;
      open = severity ? { severity, lines: [] } : null;
      if (open) sections.push(open);
      continue;
    }
    const boldSeverity = bold ? severityOf(bold[1]) : null;
    if (bold && boldSeverity) {
      open = { severity: boldSeverity, lines: bold[2] ? [bold[2]] : [] };
      sections.push(open);
      continue;
    }
    open?.lines.push(line);
  }
  return sections.map((s) => ({
    severity: s.severity,
    text: s.lines.join(" ").replace(/\s+/g, " ").trim(),
  }));
}
