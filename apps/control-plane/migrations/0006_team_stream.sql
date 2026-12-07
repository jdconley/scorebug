-- Live slots belong to a team stream now, not a match. Slots are transient (renewed every
-- alarm, stale after minutes), so the table is recreated rather than migrated.
DROP TABLE live_slots;
CREATE TABLE live_slots(
  stream_id TEXT PRIMARY KEY,
  team_id TEXT NOT NULL,
  claimed_at INTEGER NOT NULL,
  renewed_at INTEGER NOT NULL
);
