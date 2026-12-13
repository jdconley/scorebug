import { randomUUID } from 'node:crypto';
import { newSlug } from './slug.js';
import { normalizeEmail, randomToken, sha256Hex } from './state.js';

/** D1: everything that crosses teams. Emails are stored and compared normalized. */
/** A person: a device account until an identity links to it. `email` is a contact email, the
 * first verified one an identity brought. */
export type Person = {
  access?: 'teen' | 'adult' | 'revoked' | 'suspended';
  id: string;
  email: string | null;
  name: string | null;
  picture: string | null;
};
export type Provider = 'apple' | 'google';
/** An identity Apple or Google vouched for, before it is tied to a person. */
export type VerifiedIdentity = {
  provider: Provider;
  subject: string;
  email: string | null;
  emailVerified: boolean;
  name: string | null;
  picture: string | null;
};
export type LinkedIdentity = { provider: Provider; email: string | null };
export type TeamRole = 'owner' | 'member';
export type Team = {
  paused?: boolean;
  id: string;
  name: string;
  shortName: string;
  color: string;
  /** The permanent path of the team's watch page: scorebug.live/<slug>. */
  slug: string;
  createdAt: string;
};
export type TeamInvite = {
  id: string;
  teamId: string;
  email: string | null;
  createdAt: string;
  expiresAt: string;
  revokedAt: string | null;
};
type PersonRow = {
  age_band: 'adult' | 'teen' | null;
  guardian_id: string | null;
  suspended_at: number | null;
  comp_until?: number | null;
  max_concurrent_streams?: number | null;
  max_teams?: number | null;
  stripe_customer_id?: string | null;
  id: string;
  email: string | null;
  name: string | null;
  picture: string | null;
};
type TeamRow = {
  paused_at?: number | null;
  comp_until?: number | null;
  trial_used_at?: number | null;
  last_streamed_at?: number | null;
  id: string;
  name: string;
  short_name: string;
  color: string;
  slug: string | null;
  created_at: number;
};
export type TeamInviteRow = {
  id: string;
  team_id: string;
  code_hash: string;
  email: string | null;
  created_by: string;
  created_at: number;
  expires_at: number;
  revoked_at: number | null;
};

export const TICKET_TTL_MS = 2 * 60 * 1000;
export const ADMIN_DEVICE_NAME = 'admin web';
const LAST_USED_RESOLUTION_MS = 60 * 1000;
const SLUG_ATTEMPTS = 5;
const isUniqueConflict = (error: unknown) =>
  /UNIQUE constraint failed|PRIMARY KEY/i.test(String(error));
const iso = (ms: number) => new Date(ms).toISOString();

export const personView = (row: PersonRow): Person => ({
  id: row.id,
  email: row.email,
  name: row.name,
  picture: row.picture,
  ...(row.suspended_at != null
    ? { access: 'suspended' }
    : row.age_band === 'teen'
      ? { access: row.guardian_id ? 'teen' : 'revoked' }
      : row.age_band === 'adult'
        ? { access: 'adult' }
        : {}),
});
export const teamView = (row: TeamRow & { slug: string }): Team => ({
  id: row.id,
  name: row.name,
  ...(row.paused_at ? { paused: true } : {}),
  shortName: row.short_name,
  color: row.color,
  slug: row.slug,
  createdAt: iso(row.created_at),
});
export const inviteView = (row: TeamInviteRow): TeamInvite => ({
  id: row.id,
  teamId: row.team_id,
  email: row.email,
  createdAt: iso(row.created_at),
  expiresAt: iso(row.expires_at),
  revokedAt: row.revoked_at === null ? null : iso(row.revoked_at),
});

export class Directory {
  constructor(
    readonly db: D1Database,
    readonly now: () => number = Date.now,
  ) {}

  // ----------------------------------------------------------------- people

  async person(id: string): Promise<Person | null> {
    const row = await this.db
      .prepare('SELECT * FROM people WHERE id=?')
      .bind(id)
      .first<PersonRow>();
    return row ? personView(row) : null;
  }

  /** A person with no identity yet: what a phone gets on first launch. */
  async createDevicePerson(): Promise<Person> {
    const now = this.now();
    const row = await this.db
      .prepare('INSERT INTO people(id,created_at,last_seen_at) VALUES(?,?,?) RETURNING *')
      .bind(randomUUID(), now, now)
      .first<PersonRow>();
    return personView(row!);
  }

  async identityOwner(provider: Provider, subject: string): Promise<string | null> {
    const row = await this.db
      .prepare('SELECT person_id FROM identities WHERE provider=? AND subject=?')
      .bind(provider, subject)
      .first<{ person_id: string }>();
    return row?.person_id ?? null;
  }

  async identities(personId: string): Promise<LinkedIdentity[]> {
    const { results } = await this.db
      .prepare('SELECT provider, email FROM identities WHERE person_id=? ORDER BY provider')
      .bind(personId)
      .all<LinkedIdentity>();
    return results.map(({ provider, email }) => ({ provider, email }));
  }

  /** Every email a person's sign-ins vouched for, normalized. `people.email` is only the first
   * one, kept for contact, so access checks go by these. */
  async identityEmails(personId: string, provider?: Provider): Promise<string[]> {
    return (await this.identities(personId))
      .filter((i) => i.email && (!provider || i.provider === provider))
      .map((i) => normalizeEmail(i.email!));
  }

  /**
   * Ties an identity to a person (throws if the person already has this provider) and fills
   * whatever the person is missing: a verified email, the name, the picture.
   */
  async addIdentity(personId: string, identity: VerifiedIdentity): Promise<Person> {
    const now = this.now();
    const email = identity.email ? normalizeEmail(identity.email) : null;
    const contact = identity.emailVerified ? email : null;
    const [, row] = await this.db.batch<PersonRow>([
      this.db
        .prepare(
          `INSERT INTO identities(provider,subject,person_id,email,created_at)
          VALUES(?,?,?,?,?)`,
        )
        .bind(identity.provider, identity.subject, personId, email, now),
      this.db
        .prepare(
          `UPDATE people SET email=coalesce(email,?), name=coalesce(name,?),
            picture=coalesce(picture,?), last_seen_at=? WHERE id=? RETURNING *`,
        )
        .bind(contact, identity.name, identity.picture, now, personId),
    ]);
    return personView(row!.results[0]!);
  }

  async renamePerson(personId: string, name: string | null): Promise<Person> {
    const row = await this.db
      .prepare('UPDATE people SET name=? WHERE id=? RETURNING *')
      .bind(name, personId)
      .first<PersonRow>();
    return personView(row!);
  }

  /** Encrypted Apple refresh tokens, for account deletion to revoke. */
  async appleRefreshTokens(personId: string): Promise<string[]> {
    const { results } = await this.db
      .prepare(
        "SELECT refresh_token_enc FROM identities WHERE person_id=? AND provider='apple' AND refresh_token_enc IS NOT NULL",
      )
      .bind(personId)
      .all<{ refresh_token_enc: string }>();
    return results.map((row) => row.refresh_token_enc);
  }

  /** Replaces the stored refresh token of an identity (a newer Apple sign-in). */
  async setRefreshToken(identity: VerifiedIdentity, refreshTokenEnc: string): Promise<void> {
    await this.db
      .prepare('UPDATE identities SET refresh_token_enc=? WHERE provider=? AND subject=?')
      .bind(refreshTokenEnc, identity.provider, identity.subject)
      .run();
  }

  /**
   * Folds a device person into `intoId`, in one transaction: memberships move (a team both are
   * on keeps the higher role), YouTube connections move (a channel `intoId` already connected
   * keeps theirs, and teams streaming to the duplicate switch to it), invites they created are
   * credited to `intoId`, and the device person, its grants and sessions are deleted.
   */
  async mergeInto(fromId: string, intoId: string): Promise<void> {
    const db = this.db;
    await db.batch([
      db
        .prepare(
          `INSERT INTO memberships(team_id,person_id,role,created_at)
          SELECT team_id, ?2, role, created_at FROM memberships WHERE person_id=?1 AND true
          ON CONFLICT(team_id,person_id) DO UPDATE SET
            role=CASE WHEN excluded.role='owner' THEN 'owner' ELSE memberships.role END`,
        )
        .bind(fromId, intoId),
      db.prepare('DELETE FROM memberships WHERE person_id=?').bind(fromId),
      db
        .prepare(
          `UPDATE teams SET youtube_connection_id=(SELECT mine.id FROM youtube_connections mine
            JOIN youtube_connections dup ON dup.channel_id=mine.channel_id
            WHERE dup.id=teams.youtube_connection_id AND mine.person_id=?2)
          WHERE youtube_connection_id IN (SELECT dup.id FROM youtube_connections dup
            JOIN youtube_connections mine ON mine.channel_id=dup.channel_id
            WHERE dup.person_id=?1 AND mine.person_id=?2)`,
        )
        .bind(fromId, intoId),
      db
        .prepare(
          `DELETE FROM youtube_connections WHERE person_id=?1 AND channel_id IN
          (SELECT channel_id FROM youtube_connections WHERE person_id=?2)`,
        )
        .bind(fromId, intoId),
      db
        .prepare('UPDATE youtube_connections SET person_id=? WHERE person_id=?')
        .bind(intoId, fromId),
      db.prepare('DELETE FROM youtube_grants WHERE person_id=?').bind(fromId),
      db.prepare('UPDATE team_invites SET created_by=? WHERE created_by=?').bind(intoId, fromId),
      db.prepare('UPDATE subscriptions SET person_id=? WHERE person_id=?').bind(intoId, fromId),
      db
        .prepare('UPDATE stripe_subscriptions SET person_id=? WHERE person_id=?')
        .bind(intoId, fromId),
      db
        .prepare(
          `UPDATE people SET
            comp_until=CASE
              WHEN comp_until IS NULL THEN (SELECT comp_until FROM people WHERE id=?1)
              WHEN (SELECT comp_until FROM people WHERE id=?1) IS NULL THEN comp_until
              WHEN comp_until >= (SELECT comp_until FROM people WHERE id=?1) THEN comp_until
              ELSE (SELECT comp_until FROM people WHERE id=?1)
            END,
            max_concurrent_streams=CASE
              WHEN max_concurrent_streams IS NULL THEN (SELECT max_concurrent_streams FROM people WHERE id=?1)
              WHEN (SELECT max_concurrent_streams FROM people WHERE id=?1) IS NULL THEN max_concurrent_streams
              WHEN max_concurrent_streams >= (SELECT max_concurrent_streams FROM people WHERE id=?1) THEN max_concurrent_streams
              ELSE (SELECT max_concurrent_streams FROM people WHERE id=?1)
            END,
            max_teams=CASE
              WHEN max_teams IS NULL THEN (SELECT max_teams FROM people WHERE id=?1)
              WHEN (SELECT max_teams FROM people WHERE id=?1) IS NULL THEN max_teams
              WHEN max_teams >= (SELECT max_teams FROM people WHERE id=?1) THEN max_teams
              ELSE (SELECT max_teams FROM people WHERE id=?1)
            END,
            stripe_customer_id=coalesce(stripe_customer_id, (SELECT stripe_customer_id FROM people WHERE id=?1))
          WHERE id=?2`,
        )
        .bind(fromId, intoId),
      db.prepare('DELETE FROM sessions WHERE person_id=?').bind(fromId),
      db.prepare('DELETE FROM people WHERE id=?').bind(fromId),
    ]);
  }

  /** False when this App Attest key already minted an account (a replayed attestation). */
  async claimAttestKey(keyId: string): Promise<boolean> {
    const result = await this.db
      .prepare('INSERT INTO attest_keys(key_id,created_at) VALUES(?,?) ON CONFLICT DO NOTHING')
      .bind(keyId, this.now())
      .run();
    return result.meta.changes > 0;
  }

  // --------------------------------------------------------------- sessions

  async createSession(personId: string, deviceName: string | null): Promise<string> {
    const token = randomToken();
    const now = this.now();
    await this.db
      .prepare(
        'INSERT INTO sessions(token_hash,person_id,device_name,created_at,last_used_at) VALUES(?,?,?,?,?)',
      )
      .bind(sha256Hex(token), personId, deviceName, now, now)
      .run();
    return token;
  }

  /** The person a session token belongs to, or null (unknown or revoked). */
  async sessionPerson(token: string): Promise<Person | null> {
    if (!token) return null;
    const hash = sha256Hex(token);
    const row = await this.db
      .prepare(
        `SELECT people.*, sessions.last_used_at AS session_used FROM sessions
        JOIN people ON people.id=sessions.person_id WHERE token_hash=? AND revoked_at IS NULL`,
      )
      .bind(hash)
      .first<PersonRow & { session_used: number }>();
    if (!row) return null;
    const now = this.now();
    if (now - row.session_used >= LAST_USED_RESOLUTION_MS)
      await this.db
        .prepare('UPDATE sessions SET last_used_at=? WHERE token_hash=?')
        .bind(now, hash)
        .run();
    return personView(row);
  }

  /** An admin web session: made by the admin sign-in, unrevoked and younger than `maxAgeMs`. */
  async adminSessionPerson(token: string, maxAgeMs: number): Promise<Person | null> {
    if (!token) return null;
    const row = await this.db
      .prepare(
        `SELECT people.* FROM sessions JOIN people ON people.id=sessions.person_id
        WHERE token_hash=? AND revoked_at IS NULL AND device_name=? AND sessions.created_at>?`,
      )
      .bind(sha256Hex(token), ADMIN_DEVICE_NAME, this.now() - maxAgeMs)
      .first<PersonRow>();
    return row ? personView(row) : null;
  }

  async revokeSession(token: string): Promise<void> {
    await this.db
      .prepare('UPDATE sessions SET revoked_at=? WHERE token_hash=? AND revoked_at IS NULL')
      .bind(this.now(), sha256Hex(token))
      .run();
  }

  // ---------------------------------------------------------------- tickets

  async createTicket(identity: VerifiedIdentity, challenge: string): Promise<string> {
    const ticket = randomToken();
    await this.db
      .prepare(
        'INSERT INTO auth_tickets(ticket_hash,challenge,identity,expires_at) VALUES(?,?,?,?)',
      )
      .bind(sha256Hex(ticket), challenge, JSON.stringify(identity), this.now() + TICKET_TTL_MS)
      .run();
    return ticket;
  }

  /** Single use: marks the ticket used and returns its identity, or null. */
  async redeemTicket(ticket: string, challenge: string): Promise<VerifiedIdentity | null> {
    const now = this.now();
    const row = await this.db
      .prepare(
        `UPDATE auth_tickets SET used_at=? WHERE ticket_hash=? AND challenge=? AND used_at IS NULL
        AND expires_at>? RETURNING identity`,
      )
      .bind(now, sha256Hex(ticket), challenge, now)
      .first<{ identity: string }>();
    // Expired and used tickets are useless; drop them now and then.
    await this.db
      .prepare('DELETE FROM auth_tickets WHERE expires_at<?')
      .bind(now - 24 * 60 * 60 * 1000)
      .run();
    return row ? (JSON.parse(row.identity) as VerifiedIdentity) : null;
  }

  // ------------------------------------------------------------------ teams

  async teamsFor(personId: string): Promise<(Team & { role: TeamRole })[]> {
    const { results } = await this.db
      .prepare(
        `SELECT teams.*, memberships.role FROM memberships JOIN teams ON teams.id=memberships.team_id
        WHERE memberships.person_id=? ORDER BY teams.created_at, teams.id`,
      )
      .bind(personId)
      .all<TeamRow & { role: TeamRole }>();
    return Promise.all(
      results.map(async (row) => ({ ...teamView(await this.withSlug(row)), role: row.role })),
    );
  }

  async createTeam(
    personId: string,
    fields: { name: string; shortName: string; color: string },
  ): Promise<Team> {
    const id = randomUUID();
    const now = this.now();
    for (let attempt = 0; ; attempt++) {
      const slug = newSlug(fields.name);
      try {
        await this.db.batch([
          this.db
            .prepare(
              'INSERT INTO teams(id,name,short_name,color,slug,created_at) VALUES(?,?,?,?,?,?)',
            )
            .bind(id, fields.name, fields.shortName, fields.color, slug, now),
          this.db
            .prepare('INSERT INTO team_links(slug,team_id,created_at) VALUES(?,?,?)')
            .bind(slug, id, now),
          this.db
            .prepare(
              "INSERT INTO memberships(team_id,person_id,role,created_at) VALUES(?,?,'owner',?)",
            )
            .bind(id, personId, now),
        ]);
        break;
      } catch (error) {
        if (attempt >= SLUG_ATTEMPTS - 1 || !isUniqueConflict(error)) throw error;
      }
    }
    return (await this.team(id))!;
  }

  async team(id: string): Promise<Team | null> {
    const row = await this.db.prepare('SELECT * FROM teams WHERE id=?').bind(id).first<TeamRow>();
    return row ? teamView(await this.withSlug(row)) : null;
  }

  /** The team a slug leads to, and whether it is the team's current slug or an old one. */
  async teamBySlug(slug: string): Promise<{ team: Team; current: boolean } | null> {
    const link = await this.db
      .prepare('SELECT team_id FROM team_links WHERE slug=?')
      .bind(slug)
      .first<{ team_id: string }>();
    const team = link ? await this.team(link.team_id) : null;
    return team ? { team, current: team.slug === slug } : null;
  }

  /** Changes a team's slug. Every slug a team has had stays in team_links, so only the team
   * itself may take one back. */
  async setSlug(teamId: string, slug: string): Promise<'ok' | 'taken'> {
    const owner = await this.db
      .prepare('SELECT team_id FROM team_links WHERE slug=?')
      .bind(slug)
      .first<{ team_id: string }>();
    if (owner && owner.team_id !== teamId) return 'taken';
    try {
      // A slug nobody owns is a plain INSERT: losing a race hits the primary key and aborts the
      // batch. One the team already owns (an old slug) needs no new link.
      await this.db.batch([
        owner
          ? this.db.prepare('SELECT 1')
          : this.db
              .prepare('INSERT INTO team_links(slug,team_id,created_at) VALUES(?,?,?)')
              .bind(slug, teamId, this.now()),
        this.db.prepare('UPDATE teams SET slug=? WHERE id=?').bind(slug, teamId),
      ]);
    } catch (error) {
      if (isUniqueConflict(error)) return 'taken';
      throw error;
    }
    return 'ok';
  }

  /** Teams from before slugs get theirs on first read. */
  private async withSlug(row: TeamRow): Promise<TeamRow & { slug: string }> {
    if (row.slug !== null) return { ...row, slug: row.slug };
    for (let attempt = 0; attempt < SLUG_ATTEMPTS; attempt++) {
      const slug = newSlug(row.name);
      try {
        const [, update] = await this.db.batch([
          this.db
            .prepare('INSERT INTO team_links(slug,team_id,created_at) VALUES(?,?,?)')
            .bind(slug, row.id, this.now()),
          this.db.prepare('UPDATE teams SET slug=? WHERE id=? AND slug IS NULL').bind(slug, row.id),
        ]);
        // A concurrent read got there first: drop the link just added, keep theirs.
        if (update?.meta.changes === 0)
          await this.db.prepare('DELETE FROM team_links WHERE slug=?').bind(slug).run();
      } catch (error) {
        if (!isUniqueConflict(error)) throw error;
        continue;
      }
      break;
    }
    const current = await this.db
      .prepare('SELECT slug FROM teams WHERE id=?')
      .bind(row.id)
      .first<{ slug: string | null }>();
    if (!current?.slug) throw new Error('team_slug_unavailable');
    return { ...row, slug: current.slug };
  }

  async updateTeam(
    id: string,
    patch: {
      name?: string | undefined;
      shortName?: string | undefined;
      color?: string | undefined;
    },
  ): Promise<Team> {
    await this.db
      .prepare(
        'UPDATE teams SET name=coalesce(?,name), short_name=coalesce(?,short_name), color=coalesce(?,color) WHERE id=?',
      )
      .bind(patch.name ?? null, patch.shortName ?? null, patch.color ?? null, id)
      .run();
    return (await this.team(id))!;
  }

  async paused(teamId: string) {
    return !!(await this.db
      .prepare('SELECT 1 FROM teams WHERE id=? AND paused_at IS NOT NULL')
      .bind(teamId)
      .first());
  }

  async membership(teamId: string, personId: string): Promise<TeamRole | null> {
    const row = await this.db
      .prepare('SELECT role FROM memberships WHERE team_id=? AND person_id=?')
      .bind(teamId, personId)
      .first<{ role: TeamRole }>();
    return row?.role ?? null;
  }

  async members(
    teamId: string,
  ): Promise<{ personId: string; name: string | null; email: string | null; role: TeamRole }[]> {
    const { results } = await this.db
      .prepare(
        `SELECT people.id, people.name, CASE WHEN people.age_band='adult' THEN people.email END AS email, memberships.role FROM memberships
        JOIN people ON people.id=memberships.person_id WHERE team_id=?
        ORDER BY memberships.role DESC, memberships.created_at, people.id`,
      )
      .bind(teamId)
      .all<{ id: string; name: string | null; email: string | null; role: TeamRole }>();
    return results.map((r) => ({ personId: r.id, name: r.name, email: r.email, role: r.role }));
  }

  /**
   * Removes a membership unless it would leave the team without an owner. One statement, so
   * two owners leaving at once can't both succeed. Email invites for the person on this team
   * are revoked too, so their next sign-in does not put them back.
   */
  async removeMember(
    teamId: string,
    personId: string,
  ): Promise<'removed' | 'not_found' | 'last_owner'> {
    const result = await this.db
      .prepare(
        `DELETE FROM memberships WHERE team_id=?1 AND person_id=?2 AND (role='member' OR
        (SELECT COUNT(*) FROM memberships WHERE team_id=?1 AND role='owner')>1)`,
      )
      .bind(teamId, personId)
      .run();
    if (result.meta.changes > 0) {
      await this.db
        .prepare(
          `UPDATE team_invites SET revoked_at=? WHERE team_id=? AND revoked_at IS NULL
          AND email=(SELECT email FROM people WHERE id=?)`,
        )
        .bind(this.now(), teamId, personId)
        .run();
      return 'removed';
    }
    return (await this.membership(teamId, personId)) ? 'last_owner' : 'not_found';
  }

  /** The person's teams, with how many members and owners each has. */
  async membershipsWithCounts(
    personId: string,
  ): Promise<{ teamId: string; role: TeamRole; members: number; owners: number }[]> {
    const { results } = await this.db
      .prepare(
        `SELECT m.team_id, m.role,
          (SELECT COUNT(*) FROM memberships x WHERE x.team_id=m.team_id) AS members,
          (SELECT COUNT(*) FROM memberships x WHERE x.team_id=m.team_id AND x.role='owner') AS owners
        FROM memberships m WHERE m.person_id=?`,
      )
      .bind(personId)
      .all<{ team_id: string; role: TeamRole; members: number; owners: number }>();
    return results.map((r) => ({
      teamId: r.team_id,
      role: r.role,
      members: r.members,
      owners: r.owners,
    }));
  }

  /**
   * Deletes a person and everything D1 holds about them, in one transaction: their sessions,
   * identities, YouTube grants and connections (teams streaming to one lose their channel),
   * invites bound to their email, and their memberships. `eraseTeams` (teams with no one else on
   * them) go too, with their invites and match routing. On every other team they owned alone,
   * the longest-standing eligible adult becomes the owner.
   */
  async deletePerson(person: Person, eraseTeams: string[]): Promise<void> {
    const db = this.db;
    const id = person.id;
    const erase = eraseTeams.flatMap((teamId) => [
      db.prepare('DELETE FROM team_invites WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM match_codes WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM match_index WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM live_slots WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM memberships WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM team_links WHERE team_id=?').bind(teamId),
      db.prepare('DELETE FROM teams WHERE id=?').bind(teamId),
    ]);
    await db.batch([
      ...erase,
      db
        .prepare(
          `UPDATE memberships SET role='owner'
          WHERE person_id=(SELECT heir.person_id FROM memberships heir
            JOIN people p ON p.id=heir.person_id
            WHERE heir.team_id=memberships.team_id AND heir.person_id<>?1 AND p.age_band='adult' AND p.suspended_at IS NULL
            ORDER BY heir.created_at, heir.person_id LIMIT 1)
          AND team_id IN (SELECT mine.team_id FROM memberships mine
            WHERE mine.person_id=?1 AND mine.role='owner' AND NOT EXISTS(
              SELECT 1 FROM memberships other WHERE other.team_id=mine.team_id
              AND other.role='owner' AND other.person_id<>?1))`,
        )
        .bind(id),
      db
        .prepare(
          `UPDATE teams SET paused_at=?2 WHERE id IN (
        SELECT team_id FROM memberships WHERE person_id=?1 AND role='owner')
        AND NOT EXISTS(SELECT 1 FROM memberships WHERE team_id=teams.id AND person_id<>?1 AND role='owner')`,
        )
        .bind(id, this.now()),
      db.prepare('DELETE FROM memberships WHERE person_id=?').bind(id),
      ...(person.email
        ? [db.prepare('DELETE FROM team_invites WHERE email=?').bind(normalizeEmail(person.email))]
        : []),
      db
        .prepare(
          `UPDATE teams SET youtube_connection_id=NULL WHERE youtube_connection_id IN
          (SELECT id FROM youtube_connections WHERE person_id=?)`,
        )
        .bind(id),
      db.prepare('DELETE FROM youtube_connections WHERE person_id=?').bind(id),
      db.prepare('DELETE FROM youtube_grants WHERE person_id=?').bind(id),
      db
        .prepare(
          `DELETE FROM auth_tickets WHERE EXISTS(SELECT 1 FROM identities i WHERE i.person_id=?
          AND i.provider=json_extract(auth_tickets.identity,'$.provider')
          AND i.subject=json_extract(auth_tickets.identity,'$.subject'))`,
        )
        .bind(id),
      db.prepare('UPDATE subscriptions SET person_id=NULL WHERE person_id=?').bind(id),
      db.prepare('UPDATE stripe_subscriptions SET person_id=NULL WHERE person_id=?').bind(id),
      db.prepare('DELETE FROM identities WHERE person_id=?').bind(id),
      db.prepare('DELETE FROM sessions WHERE person_id=?').bind(id),
      db.prepare('DELETE FROM people WHERE id=?').bind(id),
    ]);
  }

  async teamsWithCounts(): Promise<
    (Team & {
      members: number;
      owners: number;
      compUntil: number | null;
      trialUsedAt: number | null;
    })[]
  > {
    const { results } = await this.db
      .prepare(
        `SELECT teams.*, COUNT(memberships.person_id) AS members,
          SUM(CASE WHEN memberships.role='owner' THEN 1 ELSE 0 END) AS owners
        FROM teams LEFT JOIN memberships ON memberships.team_id=teams.id
        GROUP BY teams.id ORDER BY teams.created_at, teams.id`,
      )
      .all<TeamRow & { members: number; owners: number }>();
    return Promise.all(
      results.map(async (row) => ({
        ...teamView(await this.withSlug(row)),
        members: row.members,
        owners: row.owners,
        compUntil: row.comp_until ?? null,
        trialUsedAt: row.trial_used_at ?? null,
      })),
    );
  }

  // ----------------------------------------------------------- team invites

  /** Unexpired, unrevoked invites bound to this email. */
  async emailInvites(email: string): Promise<TeamInviteRow[]> {
    const { results } = await this.db
      .prepare('SELECT * FROM team_invites WHERE email=? AND revoked_at IS NULL AND expires_at>?')
      .bind(normalizeEmail(email), this.now())
      .all<TeamInviteRow>();
    return results;
  }

  /** An unexpired, unrevoked invite for a code hash, or null. */
  liveInviteByHash(codeHash: string): Promise<TeamInviteRow | null> {
    return this.db
      .prepare(
        'SELECT * FROM team_invites WHERE code_hash=? AND revoked_at IS NULL AND expires_at>?',
      )
      .bind(codeHash, this.now())
      .first<TeamInviteRow>();
  }

  async teamInvites(teamId: string): Promise<TeamInvite[]> {
    const { results } = await this.db
      .prepare('SELECT * FROM team_invites WHERE team_id=? ORDER BY created_at DESC, id')
      .bind(teamId)
      .all<TeamInviteRow>();
    return results.map(inviteView);
  }

  async liveInviteCount(teamId: string): Promise<number> {
    const row = await this.db
      .prepare(
        'SELECT COUNT(*) AS n FROM team_invites WHERE team_id=? AND revoked_at IS NULL AND expires_at>?',
      )
      .bind(teamId, this.now())
      .first<{ n: number }>();
    return row?.n ?? 0;
  }

  /** False when the code hash is already taken (the caller retries with a new code). */
  async insertInvite(row: Omit<TeamInviteRow, 'revoked_at'>): Promise<boolean> {
    const result = await this.db
      .prepare(
        `INSERT INTO team_invites(id,team_id,code_hash,email,created_by,created_at,expires_at)
        VALUES(?,?,?,?,?,?,?) ON CONFLICT(code_hash) DO NOTHING`,
      )
      .bind(
        row.id,
        row.team_id,
        row.code_hash,
        row.email,
        row.created_by,
        row.created_at,
        row.expires_at,
      )
      .run();
    return result.meta.changes > 0;
  }

  async revokeInvite(teamId: string, inviteId: string): Promise<TeamInvite | null> {
    await this.db
      .prepare(
        'UPDATE team_invites SET revoked_at=? WHERE team_id=? AND id=? AND revoked_at IS NULL',
      )
      .bind(this.now(), teamId, inviteId)
      .run();
    const row = await this.db
      .prepare('SELECT * FROM team_invites WHERE team_id=? AND id=?')
      .bind(teamId, inviteId)
      .first<TeamInviteRow>();
    return row ? inviteView(row) : null;
  }

  /** Joins as a member; an existing membership (and its role) is kept. */
  async join(teamId: string, personId: string): Promise<void> {
    await this.db
      .prepare(
        "INSERT INTO memberships(team_id,person_id,role,created_at) VALUES(?,?,'member',?) ON CONFLICT DO NOTHING",
      )
      .bind(teamId, personId, this.now())
      .run();
  }
}
