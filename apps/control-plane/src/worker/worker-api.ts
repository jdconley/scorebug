import { WorkerEntrypoint } from 'cloudflare:workers';
import type { Env } from './env.js';

type Props = { teamId: string | null };

/**
 * http://api.internal/ for one team's stream container (an outbound intercept). It forwards
 * the worker's `/v1/worker/*` calls to that team object only, over RPC.
 */
export class WorkerApi extends WorkerEntrypoint<Env, Props> {
  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const teamId = this.ctx.props.teamId;
    if (url.hostname !== 'api.internal' || !teamId || !url.pathname.startsWith('/v1/worker/'))
      return Response.json({ error: 'forbidden' }, { status: 403 });
    const body = request.method === 'GET' ? '' : await request.text();
    const result = await this.env.TEAM.getByName(teamId).workerApi(
      request.method,
      `${url.pathname}${url.search}`,
      request.headers.get('authorization') ?? '',
      body,
    );
    return workerResponse(result);
  }
}

/** The team object's answer as a response. A 204 or 304 has no body, not an empty one. */
export function workerResponse(result: { status: number; body: string }): Response {
  const empty = result.status === 204 || result.status === 304;
  return new Response(empty ? null : result.body, {
    status: result.status,
    headers: empty
      ? { 'cache-control': 'no-store' }
      : { 'content-type': 'application/json', 'cache-control': 'no-store' },
  });
}
