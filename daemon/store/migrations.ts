// Every synced table has a TEXT (ULID) primary key, which SQLite's session extension needs to
// match rows across machines. Local-only tables are marked as such and must never be synced.

export const MIGRATIONS: { version: number; sql: string }[] = [
  {
    version: 1,
    sql: `
CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

CREATE TABLE observations (
  id TEXT PRIMARY KEY,
  current_id TEXT NOT NULL,
  source_ref TEXT NOT NULL,
  content_hash TEXT NOT NULL,
  kind TEXT NOT NULL,
  occurred_at TEXT NOT NULL,
  observed_at TEXT NOT NULL,
  actors TEXT NOT NULL,
  summary TEXT NOT NULL,
  payload TEXT NOT NULL,
  origin TEXT NOT NULL,
  UNIQUE (source_ref, content_hash)
);
CREATE INDEX observations_source_ref ON observations(source_ref);
CREATE INDEX observations_occurred_at ON observations(occurred_at);

CREATE TABLE people (
  id TEXT PRIMARY KEY,
  display_name TEXT NOT NULL,
  is_self INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);

CREATE TABLE identities (
  system TEXT NOT NULL,
  handle TEXT NOT NULL,
  person_id TEXT NOT NULL REFERENCES people(id),
  PRIMARY KEY (system, handle)
);

CREATE TABLE items (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  notes TEXT,
  status TEXT NOT NULL CHECK (status IN ('floating', 'kept', 'done', 'dismissed', 'washed_out')),
  importance REAL NOT NULL CHECK (importance >= 0 AND importance <= 1),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  last_evidence_at TEXT NOT NULL,
  closed_at TEXT,
  merged_into TEXT REFERENCES items(id),
  created_by_tide TEXT
);
CREATE INDEX items_status ON items(status);

CREATE TABLE item_evidence (
  item_id TEXT NOT NULL REFERENCES items(id),
  observation_id TEXT NOT NULL REFERENCES observations(id),
  added_at TEXT NOT NULL,
  PRIMARY KEY (item_id, observation_id)
);
CREATE INDEX item_evidence_observation ON item_evidence(observation_id);

CREATE TABLE item_people (
  item_id TEXT NOT NULL REFERENCES items(id),
  person_id TEXT NOT NULL REFERENCES people(id),
  role TEXT NOT NULL CHECK (role IN ('requester', 'stakeholder', 'waiting_on', 'should_tell')),
  note TEXT,
  PRIMARY KEY (item_id, person_id, role)
);

-- The user's decisions, append-only. Status changes on items are written alongside.
CREATE TABLE actions (
  id TEXT PRIMARY KEY,
  item_id TEXT REFERENCES items(id),
  kind TEXT NOT NULL CHECK (kind IN ('keep', 'dismiss', 'done', 'reopen')),
  payload TEXT NOT NULL DEFAULT '{}',
  at TEXT NOT NULL,
  origin TEXT NOT NULL
);
CREATE INDEX actions_item ON actions(item_id);

CREATE TABLE tides (
  id TEXT PRIMARY KEY,
  machine TEXT NOT NULL,
  started_at TEXT NOT NULL,
  finished_at TEXT,
  status TEXT NOT NULL CHECK (status IN ('running', 'ok', 'error')),
  backend TEXT NOT NULL,
  model TEXT,
  prompt_version TEXT NOT NULL,
  observation_count INTEGER NOT NULL,
  ops TEXT,
  rejected_ops TEXT,
  error TEXT,
  cost_usd REAL,
  input_tokens INTEGER,
  output_tokens INTEGER,
  duration_ms INTEGER
);

-- Which observations each successful tide consumed. "New" observations are those in no tide.
CREATE TABLE tide_inputs (
  tide_id TEXT NOT NULL REFERENCES tides(id),
  observation_id TEXT NOT NULL REFERENCES observations(id),
  PRIMARY KEY (tide_id, observation_id)
);
CREATE INDEX tide_inputs_observation ON tide_inputs(observation_id);

-- Local only: per-machine polling state.
CREATE TABLE cursors (
  current_id TEXT PRIMARY KEY,
  cursor TEXT,
  polled_at TEXT,
  last_error TEXT
);

-- Local only: the short numbers the user types (#12).
CREATE TABLE item_aliases (
  n INTEGER PRIMARY KEY AUTOINCREMENT,
  item_id TEXT NOT NULL UNIQUE
);

CREATE VIEW dismissals AS
  SELECT DISTINCT a.id AS action_id, a.item_id, a.at, o.current_id
  FROM actions a
  JOIN item_evidence e ON e.item_id = a.item_id
  JOIN observations o ON o.id = e.observation_id
  WHERE a.kind = 'dismiss';
`,
  },
  {
    // Who each current polls as on this machine (e.g. a GitHub login), for the app's settings.
    version: 2,
    sql: `ALTER TABLE cursors ADD COLUMN account TEXT;`,
  },
  {
    // A tide's suggestion that a kept item is done (e.g. the user pushed the fix), as JSON:
    // {reason, at, observationIds, tideId}. Written by the tide machine like the rest of items;
    // the user's answer is an action, so it stays shown only until the item's next action.
    version: 3,
    sql: `ALTER TABLE items ADD COLUMN done_suggestion TEXT;`,
  },
];
