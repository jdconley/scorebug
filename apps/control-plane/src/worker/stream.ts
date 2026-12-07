import { formatSrtUrl } from '../srt-url.js';
import type { Env } from './env.js';

/**
 * Persistent live input names: `scorebug:<teamId>:<kind>`, so the daily sweep can find their
 * owner. `camera` takes the phone's SRT; `view` takes the container's composed RTMPS.
 */
export const INPUT_PREFIX = 'scorebug:';
export type InputKind = 'camera' | 'view';
export const teamInputName = (teamId: string, kind: InputKind) =>
  `${INPUT_PREFIX}${teamId}:${kind}`;
/** `kind` is null for any other suffix, such as a leftover per-match input. */
export function parseInputName(
  name: string | null | undefined,
): { teamId: string; kind: InputKind | null } | null {
  if (!name?.startsWith(INPUT_PREFIX)) return null;
  const [teamId, suffix, extra] = name.slice(INPUT_PREFIX.length).split(':');
  if (!teamId || !suffix || extra !== undefined) return null;
  return { teamId, kind: suffix === 'camera' || suffix === 'view' ? suffix : null };
}

/**
 * How long SRT may spend resending lost video before it gives up on it. At SRT's default
 * (120 ms) a cellular stall of a second or so makes the phone discard video, and Stream
 * passes the damaged frames on: smeared blocks until the next keyframe. 2 s rides out such
 * stalls for ~1.9 s more delay, which SCORE_DELAY_MS accounts for. The phone applies the
 * URL's `latency`; Stream accepts it (negotiated as the larger side's).
 */
export const SRT_LATENCY_MS = 2000;

/** Both URLs carry credentials (passphrase and stream ID). Never log them. */
export type LiveInput = {
  uid: string;
  /** The phone publishes here over SRT. */
  publishUrl: string;
  /**
   * The team container pulls this RTMPS playback URL. Stream's SRT playback corrupts the
   * iPhone's feed (every frame fails to decode a few macroblock rows in); RTMPS is clean.
   */
  readUrl: string;
  /** RTMPS publish URL with the stream key: the container pushes its composed output here. */
  ingestUrl: string;
  /** The HLS manifest viewers play; null when Stream reports none. */
  playbackUrl: string | null;
  /** Stream keeps a recording of each broadcast on this input. */
  recording: boolean;
};
export type ListedInput = { uid: string; name: string | null; createdAt: number };

export class StreamError extends Error {
  constructor(
    readonly code: 'stream_unavailable' | 'stream_error',
    readonly status?: number,
  ) {
    super(code);
  }
}

/** Cloudflare Stream live inputs, behind an interface so tests need no network. */
export interface StreamApi {
  createInput(name: string, options: { record: boolean }): Promise<LiveInput>;
  /** Null when the input does not exist. */
  input(uid: string): Promise<LiveInput | null>;
  /** Missing inputs are fine. */
  deleteInput(uid: string): Promise<void>;
  listInputs(): Promise<ListedInput[]>;
  /** Turns recording on or off for later broadcasts. Null when the input does not exist. */
  setRecording(uid: string, record: boolean): Promise<LiveInput | null>;
  /**
   * Deletes the input's recorded videos. A video already gone counts as deleted. One still
   * in progress (Stream refuses with 409 for ~20 s after a broadcast ends) is `pending`.
   * Another failure does not stop the rest; the first such failure is thrown at the end.
   */
  deleteRecordings(inputUid: string): Promise<{ deleted: number; pending: number }>;
  /** Simulcasts the input to an RTMP(S) destination. Returns the output's uid. */
  addOutput(inputUid: string, url: string, streamKey: string): Promise<string>;
  /** The input's live outputs; none when the input does not exist. */
  outputs(inputUid: string): Promise<{ uid: string }[]>;
  /** Missing outputs are fine. */
  deleteOutput(inputUid: string, outputUid: string): Promise<void>;
}

type SrtEndpoint = { url?: string; streamId?: string; passphrase?: string };
type RtmpsEndpoint = { url?: string; streamKey?: string };
type InputResource = {
  uid?: string;
  created?: string;
  meta?: { name?: string };
  srt?: SrtEndpoint;
  rtmps?: RtmpsEndpoint;
  rtmpsPlayback?: RtmpsEndpoint;
  playback?: { hls?: string };
  recording?: { mode?: string };
};

/** A still of the live video: `<origin>/<inputUid>/thumbnails/thumbnail.jpg?height=<h>`. Null for a URL that is not one. */
export function posterUrl(playbackUrl: string, height: number): string | null {
  try {
    const url = new URL(playbackUrl);
    const uid = url.pathname.split('/')[1];
    return uid ? `${url.origin}/${uid}/thumbnails/thumbnail.jpg?height=${height}` : null;
  } catch {
    return null;
  }
}

function rtmpsUrl(endpoint: RtmpsEndpoint | undefined): string {
  if (!endpoint?.url || !endpoint.streamKey) throw new StreamError('stream_error');
  const url = new URL(endpoint.url.endsWith('/') ? endpoint.url : `${endpoint.url}/`);
  if (url.protocol !== 'rtmps:') throw new StreamError('stream_error');
  return new URL(encodeURIComponent(endpoint.streamKey), url).toString();
}

function srtUrl(endpoint: SrtEndpoint | undefined): string {
  if (!endpoint?.url || !endpoint.streamId || !endpoint.passphrase)
    throw new StreamError('stream_error');
  const url = new URL(endpoint.url);
  url.search = '';
  url.searchParams.set('passphrase', endpoint.passphrase);
  url.searchParams.set('streamid', endpoint.streamId);
  url.searchParams.set('latency', String(SRT_LATENCY_MS));
  return formatSrtUrl(url);
}

export function realStream(
  env: Pick<Env, 'CF_ACCOUNT_ID' | 'STREAM_API_TOKEN'>,
  fetcher: typeof fetch = fetch,
): StreamApi {
  async function call<T>(
    method: string,
    path: string,
    body?: unknown,
    root = '/live_inputs',
  ): Promise<T | null> {
    let response: Response;
    try {
      response = await fetcher(
        `https://api.cloudflare.com/client/v4/accounts/${env.CF_ACCOUNT_ID}/stream${root}${path}`,
        {
          method,
          headers: {
            authorization: `Bearer ${env.STREAM_API_TOKEN}`,
            ...(body === undefined ? {} : { 'content-type': 'application/json' }),
          },
          ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        },
      );
    } catch {
      throw new StreamError('stream_unavailable');
    }
    if (response.status === 404) {
      await response.body?.cancel();
      return null;
    }
    if (!response.ok) {
      await response.body?.cancel();
      throw new StreamError(
        response.status >= 500 ? 'stream_unavailable' : 'stream_error',
        response.status,
      );
    }
    const text = await response.text();
    return text ? ((JSON.parse(text) as { result?: T }).result ?? null) : null;
  }

  const liveInput = (input: InputResource & { uid: string }): LiveInput => ({
    uid: input.uid,
    publishUrl: srtUrl(input.srt),
    readUrl: rtmpsUrl(input.rtmpsPlayback),
    ingestUrl: rtmpsUrl(input.rtmps),
    playbackUrl: input.playback?.hls ?? null,
    recording: input.recording?.mode === 'automatic',
  });

  return {
    async createInput(name, { record }) {
      const input = await call<InputResource>('POST', '', {
        meta: { name },
        recording: { mode: record ? 'automatic' : 'off' },
      });
      if (!input?.uid) throw new StreamError('stream_error');
      return liveInput({ ...input, uid: input.uid });
    },
    async input(uid) {
      const input = await call<InputResource>('GET', `/${encodeURIComponent(uid)}`);
      return input?.uid ? liveInput({ ...input, uid: input.uid }) : null;
    },
    async deleteInput(uid) {
      await call('DELETE', `/${encodeURIComponent(uid)}`);
    },
    async listInputs() {
      const inputs = (await call<InputResource[]>('GET', '')) ?? [];
      return inputs
        .filter((input): input is InputResource & { uid: string } => Boolean(input.uid))
        .map((input) => ({
          uid: input.uid,
          name: input.meta?.name ?? null,
          createdAt: input.created ? Date.parse(input.created) : 0,
        }));
    },
    async setRecording(uid, record) {
      const input = await call<InputResource>('PUT', `/${encodeURIComponent(uid)}`, {
        recording: { mode: record ? 'automatic' : 'off' },
      });
      return input?.uid ? liveInput({ ...input, uid: input.uid }) : null;
    },
    async deleteRecordings(inputUid) {
      const videos =
        (await call<{ uid?: string; status?: { state?: string } }[]>(
          'GET',
          `/${encodeURIComponent(inputUid)}/videos`,
        )) ?? [];
      let deleted = 0;
      let pending = 0;
      let failure: unknown = null;
      for (const video of videos) {
        if (!video.uid) continue;
        if (video.status?.state === 'live-inprogress') {
          pending++;
          continue;
        }
        try {
          await call('DELETE', `/${encodeURIComponent(video.uid)}`, undefined, '');
          deleted++;
        } catch (error) {
          if (error instanceof StreamError && error.status === 409) pending++;
          else failure ??= error;
        }
      }
      if (failure) throw failure;
      return { deleted, pending };
    },
    async addOutput(inputUid, url, streamKey) {
      const output = await call<{ uid?: string }>(
        'POST',
        `/${encodeURIComponent(inputUid)}/outputs`,
        { url, streamKey, enabled: true },
      );
      if (!output?.uid) throw new StreamError('stream_error');
      return output.uid;
    },
    async outputs(inputUid) {
      const outputs =
        (await call<{ uid?: string }[]>('GET', `/${encodeURIComponent(inputUid)}/outputs`)) ?? [];
      return outputs.flatMap((output) => (output.uid ? [{ uid: output.uid }] : []));
    },
    async deleteOutput(inputUid, outputUid) {
      await call(
        'DELETE',
        `/${encodeURIComponent(inputUid)}/outputs/${encodeURIComponent(outputUid)}`,
      );
    },
  };
}
