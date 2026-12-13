-- Existing accounts stay unclassified until their next age check. Never infer adulthood
-- from team role, a linked provider, or a device's attestation.
ALTER TABLE people ADD COLUMN age_band TEXT CHECK(age_band IN ('adult','teen'));
ALTER TABLE people ADD COLUMN accepted_at INTEGER;
ALTER TABLE people ADD COLUMN guardian_id TEXT REFERENCES people(id) ON DELETE SET NULL;
ALTER TABLE people ADD COLUMN suspended_at INTEGER;
CREATE INDEX people_guardian ON people(guardian_id);
CREATE TABLE guardian_codes(
  guardian_id TEXT PRIMARY KEY REFERENCES people(id) ON DELETE CASCADE,
  digest TEXT NOT NULL UNIQUE,
  issued_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);
-- Keep the code consumption in the same transaction as enrollment. A failed
-- enrollment cannot create an approved teen or consume someone else's code.
CREATE TRIGGER consume_guardian_insert AFTER INSERT ON people WHEN NEW.guardian_id IS NOT NULL
BEGIN
  DELETE FROM guardian_codes WHERE guardian_id=NEW.guardian_id;
END;
CREATE TRIGGER consume_guardian_update AFTER UPDATE OF guardian_id ON people WHEN NEW.guardian_id IS NOT NULL
BEGIN
  DELETE FROM guardian_codes WHERE guardian_id=NEW.guardian_id;
END;
CREATE TRIGGER suspend_guardian AFTER UPDATE OF suspended_at ON people WHEN NEW.suspended_at IS NOT NULL
BEGIN
  DELETE FROM guardian_codes WHERE guardian_id=NEW.id;
  UPDATE people SET guardian_id=NULL WHERE guardian_id=NEW.id;
END;

-- One open report per team and reason. No free text, images or viewer identity.
ALTER TABLE teams ADD COLUMN paused_at INTEGER;
CREATE TABLE safety_reports(
  team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
  reason TEXT NOT NULL,
  reported_at INTEGER NOT NULL,
  PRIMARY KEY(team_id,reason)
);
