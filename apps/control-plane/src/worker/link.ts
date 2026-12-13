import { enroll } from './age-access.js';
import type { Directory, Person, VerifiedIdentity } from './directory.js';
import { serverTime } from './http.js';
import { normalizeEmail } from './state.js';

export type LinkResult =
  | { ok: true; person: Person }
  | {
      ok: false;
      error: 'identity_in_use' | 'provider_linked' | 'age_mismatch' | 'age_check_required';
    };

/**
 * What every sign-in does with an identity Apple or Google vouched for (`current` is the
 * person whose session came with it, if any):
 *
 * - A new identity links to `current`, or makes a person when there is none.
 * - An identity that already belongs to someone signs in as them. If `current` is a device
 *   account (no identities), its team memberships and YouTube connections move to that person
 *   and it is deleted. A `current` with identities of its own is never folded away.
 * - One identity per provider per person.
 * - A verified email joins every live team invite bound to it.
 */
export async function linkIdentity(
  dir: Directory,
  current: Person | null,
  identity: VerifiedIdentity,
  registration: 'existing' | 'adult' | 'unclassified' = 'unclassified',
): Promise<LinkResult> {
  const ownerId = await dir.identityOwner(identity.provider, identity.subject);
  let person: Person;
  if (ownerId) {
    if (current && current.id !== ownerId) {
      if ((await dir.identities(current.id)).length > 0)
        return { ok: false, error: 'identity_in_use' };
      const target = await dir.person(ownerId);
      if (
        current.access !== target?.access ||
        (current.access === 'teen' &&
          !(await dir.db
            .prepare(
              'SELECT 1 FROM people a JOIN people b ON a.guardian_id=b.guardian_id WHERE a.id=? AND b.id=?',
            )
            .bind(current.id, ownerId)
            .first()))
      )
        return { ok: false, error: 'age_mismatch' };
      await dir.mergeInto(current.id, ownerId);
    }
    person = (await dir.person(ownerId))!;
  } else if (current) {
    if ((await dir.identities(current.id)).some((i) => i.provider === identity.provider))
      return { ok: false, error: 'provider_linked' };
    person = await dir.addIdentity(current.id, identity);
  } else {
    if (registration === 'existing') return { ok: false, error: 'age_check_required' };
    const fresh =
      registration === 'adult'
        ? (await enroll(dir, '', { band: 'adult', accept: true }))!
        : await dir.createDevicePerson();
    person = await dir.addIdentity(fresh.id, identity);
  }
  if (identity.emailVerified && identity.email)
    for (const invite of await dir.emailInvites(normalizeEmail(identity.email)))
      await dir.join(invite.team_id, person.id);
  return { ok: true, person };
}

/** A new session for whoever a sign-in landed on. The session it came with (a device account's,
 * or one that just merged away) is revoked: one phone, one session. */
export async function issueSession(
  dir: Directory,
  person: Person,
  deviceName: string | null,
  previousToken: string,
) {
  if (previousToken) await dir.revokeSession(previousToken);
  const token = await dir.createSession(person.id, deviceName);
  return { token, person, serverTime: serverTime() };
}
