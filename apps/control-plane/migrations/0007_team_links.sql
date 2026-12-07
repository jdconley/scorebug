ALTER TABLE teams ADD COLUMN slug TEXT;
CREATE UNIQUE INDEX teams_slug ON teams(slug);
-- Every slug a team has had: old links redirect to the current one; none is reused.
CREATE TABLE team_links(slug TEXT PRIMARY KEY, team_id TEXT NOT NULL REFERENCES teams(id), created_at INTEGER NOT NULL);
CREATE INDEX team_links_team ON team_links(team_id);
