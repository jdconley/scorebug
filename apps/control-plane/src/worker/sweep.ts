import { Channels, SLOT_STALE_MS } from './channels.js';
import type { Env } from './env.js';
import type { MediaAdapters } from './media-adapters.js';
import { parseInputName } from './stream.js';
import { YouTubeError } from './youtube.js';

const DAY_MS = 24 * 60 * 60 * 1000;
/** An input this new may be mid-create in its team object; leave it for tomorrow. */
const INPUT_GRACE_MS = 60 * 60 * 1000;

export type SweepResult = {
  teams: number;
  deletedInputs: number;
  failedTeams: number;
  failedDeletes: number;
  /** Cloudflare Stream would not list its inputs, so leftovers were not looked for. */
  listFailed: boolean;
  revokedConnections: number;
  expiredGrants: number;
};

/**
 * Daily backstop for the team objects' own guards, plus YouTube API Services revocation cleanup.
 * - Visits every team that could have something running, stops orphaned containers, and deletes
 *   leftover per-match Stream inputs.
 * - Checks every stored YouTube connection against Google's OAuth token endpoint (0 YouTube Data
 *   API quota) and deletes any connection whose grant was revoked at myaccount.google.com/permissions
 *   so revoked YouTube authorized data is removed within 24 hours (well inside Google's 7-day rule).
 */
export async function sweep(
  env: Env,
  adapters: MediaAdapters,
  now = Date.now(),
): Promise<SweepResult> {
  await env.DB.batch([
    env.DB.prepare('DELETE FROM guardian_codes WHERE expires_at<=?').bind(now),
    env.DB.prepare('DELETE FROM safety_reports WHERE reported_at<?').bind(now - 30 * DAY_MS),
  ]);
  let listFailed = false;
  let inputs: { uid: string; name: string | null; createdAt: number }[] = [];
  try {
    inputs = await adapters.stream.listInputs();
  } catch (error) {
    listFailed = true;
    console.error('sweep_stream_list_failed', String(error));
  }
  const ours = inputs.flatMap((input) => {
    const owner = parseInputName(input.name);
    return owner ? [{ ...input, ...owner }] : [];
  });
  const [slots, recent] = await Promise.all([
    env.DB.prepare('SELECT DISTINCT team_id FROM live_slots').all<{ team_id: string }>(),
    env.DB.prepare('SELECT DISTINCT team_id FROM match_index WHERE created_at>?')
      .bind(now - 2 * DAY_MS)
      .all<{ team_id: string }>(),
  ]);
  const teams = new Set([
    ...slots.results.map((row) => row.team_id),
    ...recent.results.map((row) => row.team_id),
    ...ours.map((input) => input.teamId),
  ]);
  const referenced = new Set<string>();
  const unreachable = new Set<string>();
  for (const teamId of teams) {
    try {
      const result = await env.TEAM.getByName(teamId).sweep(teamId);
      for (const uid of result.inputs) referenced.add(uid);
    } catch (error) {
      unreachable.add(teamId);
      console.error('sweep_team_failed', teamId, String(error));
    }
  }
  let deletedInputs = 0;
  let failedDeletes = 0;
  for (const input of ours) {
    if (referenced.has(input.uid) || unreachable.has(input.teamId)) continue;
    if (now - input.createdAt < INPUT_GRACE_MS) continue;
    console.error('sweep_orphan_input', input.uid, input.teamId, input.name);
    try {
      await adapters.stream.deleteInput(input.uid);
      deletedInputs++;
    } catch (error) {
      failedDeletes++;
      console.error('sweep_input_delete_failed', input.uid, String(error));
    }
  }
  await env.DB.prepare('DELETE FROM live_slots WHERE renewed_at<?')
    .bind(now - SLOT_STALE_MS)
    .run();

  const store = new Channels(env.DB, env.SERVER_SECRET, () => now);
  const expiredGrants = await store.purgeExpiredGrants();
  let revokedConnections = 0;
  for (const row of await store.allConnections()) {
    const refreshToken = await store.refreshToken(row);
    let revoked = !refreshToken;
    if (refreshToken) {
      try {
        await adapters.youtube.accessToken(refreshToken);
      } catch (error) {
        if (error instanceof YouTubeError && error.code === 'invalid_grant') {
          revoked = true;
        } else {
          console.warn('sweep_youtube_check_failed', row.id, String(error));
        }
      }
    }
    if (!revoked) continue;
    for (const teamId of await store.teamsOnConnection(row.id)) {
      try {
        await env.TEAM.getByName(teamId).releaseConnections(teamId, [row.id]);
      } catch (error) {
        console.warn('sweep_release_connection_failed', teamId, row.id, String(error));
      }
    }
    await store.removeById(row.id);
    revokedConnections++;
    console.log('sweep_revoked_youtube_deleted', row.id);
  }

  return {
    teams: teams.size,
    deletedInputs,
    failedTeams: unreachable.size,
    failedDeletes,
    listFailed,
    revokedConnections,
    expiredGrants,
  };
}
