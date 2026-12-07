-- Accounts without a forced sign-in (match day part 2).
-- A person is a device account until an identity (Apple or Google) links to it, so people lose
-- google_sub and email becomes optional. Sign-in tickets carry the verified identity instead of
-- a person: redeeming one decides whether it links, signs in or merges.
--
-- people is rebuilt in place: copy it aside, drop it, create it again and insert the rows back.
-- Re-inserting under the table's own name is what clears the deferred foreign key violations
-- the drop leaves on memberships, sessions and the YouTube tables.
PRAGMA defer_foreign_keys = on;

CREATE TABLE people_copy AS SELECT * FROM people;

DROP TABLE auth_tickets;
DROP TABLE people;
CREATE TABLE people(
  id TEXT PRIMARY KEY,
  email TEXT,
  name TEXT,
  picture TEXT,
  created_at INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL
);
INSERT INTO people(id,email,name,picture,created_at,last_seen_at)
  SELECT id,email,name,picture,created_at,last_seen_at FROM people_copy;
CREATE INDEX people_email ON people(email);

CREATE TABLE identities(
  provider TEXT NOT NULL CHECK(provider IN ('apple','google')),
  subject TEXT NOT NULL,
  person_id TEXT NOT NULL REFERENCES people(id),
  email TEXT,
  -- Apple only: the refresh token account deletion revokes (secret-box encrypted).
  refresh_token_enc TEXT,
  created_at INTEGER NOT NULL,
  PRIMARY KEY(provider, subject),
  UNIQUE(person_id, provider)
);
CREATE INDEX identities_person ON identities(person_id);
INSERT INTO identities(provider,subject,person_id,email,created_at)
  SELECT 'google',google_sub,id,email,created_at FROM people_copy;
DROP TABLE people_copy;

-- A two-minute ticket from the Google callback: the verified identity, as JSON.
CREATE TABLE auth_tickets(
  ticket_hash TEXT PRIMARY KEY,
  challenge TEXT NOT NULL,
  identity TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  used_at INTEGER
);

-- App Attest key IDs already used to mint a device account: an attestation works once.
CREATE TABLE attest_keys(
  key_id TEXT PRIMARY KEY,
  created_at INTEGER NOT NULL
);
