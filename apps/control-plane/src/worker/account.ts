import type { Context } from 'hono';
import type { Directory, Person } from './directory.js';
import type { Env, PersonEnv } from './env.js';
import type { AppleSignIn } from './apple.js';
import type { GoogleOAuth } from './google.js';
import { revokeAgentGrants } from './agent-oauth.js';
import { APPLE_REFRESH_TOKEN, open } from './secret-box.js';
import { channels } from './youtube-routes.js';

/**
 * Deletes a person's account for good (used by both DELETE /v1/me and POST /account/delete).
 *
 * - Teams with no one else on them are deleted, with their matches and channel binding.
 * - On teams with other people the person just leaves; if they were the only owner, the
 *   longest-standing eligible adult becomes the owner. Pause teams with no successor.
 * - Every match broadcasting to one of their YouTube channels stops first and its broadcast
 *   ends, while the stored token still works. Then Google's grants are revoked (best effort)
 *   and the stored tokens deleted.
 * - Sign in with Apple's refresh token is revoked (best effort).
 * - AI agents' grants are revoked, so connected agents stop working.
 * - Sessions go last, with the person, so every token stops working.
 */
export async function deleteAccountForPerson(
  env: Env,
  dir: Directory,
  person: Person,
  google: GoogleOAuth,
  apple: AppleSignIn,
): Promise<void> {
  const store = channels({ env }, dir.now);
  const [memberships, connections, streaming] = await Promise.all([
    dir.membershipsWithCounts(person.id),
    store.connections(person.id),
    store.teamsOnConnectionsOf(person.id),
  ]);
  const erase = memberships.filter((m) => m.members === 1).map((m) => m.teamId);
  const erased = new Set(erase);
  for (const teamId of erase) await env.TEAM.getByName(teamId).erase(teamId);
  if (connections.length > 0) {
    const ids = connections.map((connection) => connection.id);
    const teams = new Set([...memberships.map((m) => m.teamId), ...streaming]);
    for (const teamId of teams)
      if (!erased.has(teamId)) await env.TEAM.getByName(teamId).releaseConnections(teamId, ids);
  }
  for (const token of await store.refreshTokensFor(person.id)) {
    try {
      await google.revoke(token);
    } catch (error) {
      console.warn('google_revoke_failed', String(error));
    }
  }
  for (const sealed of await dir.appleRefreshTokens(person.id)) {
    const refreshToken = await open(env.SERVER_SECRET, APPLE_REFRESH_TOKEN, sealed);
    if (!refreshToken) continue;
    try {
      await apple.revoke(refreshToken);
    } catch (error) {
      console.warn('apple_revoke_failed', String(error));
    }
  }
  await revokeAgentGrants(env, person.id);
  await dir.deletePerson(person, erase);
  for (const m of memberships) {
    if (m.role !== 'owner' || m.owners !== 1 || erased.has(m.teamId)) continue;
    if (await dir.paused(m.teamId)) await env.TEAM.getByName(m.teamId).stopForReview(m.teamId);
  }
  console.log('account_deleted', erase.length);
}

/** Deletes the signed-in person's account for good (DELETE /v1/me). */
export async function deleteAccount(
  c: Context<PersonEnv>,
  google: GoogleOAuth,
  apple: AppleSignIn,
): Promise<void> {
  return deleteAccountForPerson(c.env, c.var.directory, c.var.person, google, apple);
}
