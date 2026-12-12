import { env as workerEnv } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import type { Env } from '../src/worker/env.js';
import { parseInputName, posterUrl, realStream, teamInputName } from '../src/worker/stream.js';
import { sweep } from '../src/worker/sweep.js';
import { resetFakes } from './fake-media.js';

const env = { CF_ACCOUNT_ID: 'acct', STREAM_API_TOKEN: 'token' };

function fetcher(result: unknown): typeof fetch {
  return (async () =>
    new Response(JSON.stringify({ result, success: true }), {
      headers: { 'content-type': 'application/json' },
    })) as unknown as typeof fetch;
}

describe('realStream', () => {
  it('reads the container feed from RTMPS playback, not SRT playback', async () => {
    const stream = realStream(
      env,
      fetcher({
        uid: 'abc',
        srt: { url: 'srt://live.cloudflare.com:778', streamId: 'abc', passphrase: 'pub' },
        srtPlayback: {
          url: 'srt://live.cloudflare.com:778',
          streamId: 'playabc',
          passphrase: 'play',
        },
        rtmps: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'pushkey' },
        rtmpsPlayback: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'playkey' },
      }),
    );
    const input = await stream.createInput('scorebug:t:g', { record: false });
    expect(input.ingestUrl).toBe('rtmps://live.cloudflare.com:443/live/pushkey');
    expect(input.readUrl).toBe('rtmps://live.cloudflare.com:443/live/playkey');
    expect(input.publishUrl).toMatch(
      /^srt:\/\/live\.cloudflare\.com:778\?passphrase=pub&streamid=abc&latency=4000$/,
    );
  });

  it('refuses an input without RTMPS playback', async () => {
    const stream = realStream(
      env,
      fetcher({
        uid: 'abc',
        srt: { url: 'srt://live.cloudflare.com:778', streamId: 'abc', passphrase: 'pub' },
      }),
    );
    await expect(stream.createInput('scorebug:t:g', { record: false })).rejects.toThrow(
      'stream_error',
    );
  });
});

type Recorded = { url: string; method: string; body: unknown };

function recorder(responses: Response[]): { fetcher: typeof fetch; calls: Recorded[] } {
  const calls: Recorded[] = [];
  const fetcher = (async (url: string, init?: RequestInit) => {
    calls.push({
      url,
      method: init?.method ?? 'GET',
      body: init?.body ? JSON.parse(init.body as string) : undefined,
    });
    return responses.shift() ?? new Response('{}');
  }) as unknown as typeof fetch;
  return { fetcher, calls };
}

const json = (result: unknown, status = 200) =>
  new Response(JSON.stringify({ result, success: status < 400 }), { status });

describe('live outputs', () => {
  const base = 'https://api.cloudflare.com/client/v4/accounts/acct/stream/live_inputs';

  it('adds a live output to YouTube and removes it', async () => {
    const { fetcher, calls } = recorder([
      json({ uid: 'out1' }),
      new Response(null, { status: 200 }),
      new Response('{}', { status: 404 }),
    ]);
    const stream = realStream(env, fetcher);
    await expect(
      stream.addOutput('in1', 'rtmps://a.rtmps.youtube.com/live2', 'key-1'),
    ).resolves.toBe('out1');
    expect(calls[0]).toEqual({
      url: `${base}/in1/outputs`,
      method: 'POST',
      body: { url: 'rtmps://a.rtmps.youtube.com/live2', streamKey: 'key-1', enabled: true },
    });
    await stream.deleteOutput('in1', 'out1');
    expect(calls[1]).toMatchObject({ url: `${base}/in1/outputs/out1`, method: 'DELETE' });
    await expect(stream.deleteOutput('in1', 'gone')).resolves.toBeUndefined();
  });

  it('lists an input’s live outputs', async () => {
    const { fetcher, calls } = recorder([
      json([
        { uid: 'out1', url: 'rtmps://a.rtmps.youtube.com/live2', streamKey: 'k', enabled: true },
        { uid: 'out2', url: 'rtmps://b/live2', streamKey: 'k2', enabled: true },
      ]),
      new Response('{}', { status: 404 }),
    ]);
    const stream = realStream(env, fetcher);
    await expect(stream.outputs('in1')).resolves.toEqual([{ uid: 'out1' }, { uid: 'out2' }]);
    expect(calls[0]).toEqual({ url: `${base}/in1/outputs`, method: 'GET', body: undefined });
    await expect(stream.outputs('gone')).resolves.toEqual([]);
  });

  it('refuses an output Stream did not create', async () => {
    const stream = realStream(env, recorder([json({})]).fetcher);
    await expect(stream.addOutput('in1', 'rtmps://x/live2', 'k')).rejects.toThrow('stream_error');
  });

  it('reads an input with its container ingest URL', async () => {
    const { fetcher, calls } = recorder([
      json({
        uid: 'in1',
        srt: { url: 'srt://live.cloudflare.com:778', streamId: 'in1', passphrase: 'pub' },
        rtmps: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'k' },
        rtmpsPlayback: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'p' },
      }),
      new Response('{}', { status: 404 }),
    ]);
    const stream = realStream(env, fetcher);
    const input = await stream.input('in1');
    expect(calls[0]).toMatchObject({ url: `${base}/in1`, method: 'GET' });
    expect(input).toMatchObject({
      uid: 'in1',
      ingestUrl: 'rtmps://live.cloudflare.com:443/live/k',
      readUrl: 'rtmps://live.cloudflare.com:443/live/p',
    });
    await expect(stream.input('missing')).resolves.toBeNull();
  });
});

describe('viewing and recordings', () => {
  const base = 'https://api.cloudflare.com/client/v4/accounts/acct/stream';
  const resource = {
    uid: 'in1',
    srt: { url: 'srt://live.cloudflare.com:778', streamId: 'in1', passphrase: 'pub' },
    rtmps: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'k' },
    rtmpsPlayback: { url: 'rtmps://live.cloudflare.com:443/live/', streamKey: 'p' },
    playback: { hls: 'https://customer-x.cloudflarestream.com/in1/manifest/video.m3u8' },
    recording: { mode: 'automatic' },
  };

  it('creates an input that records, with its HLS playback URL', async () => {
    const { fetcher, calls } = recorder([json(resource)]);
    const input = await realStream(env, fetcher).createInput('scorebug:t:view', { record: true });
    expect(calls[0]!.body).toMatchObject({ recording: { mode: 'automatic' } });
    expect(input).toMatchObject({
      playbackUrl: 'https://customer-x.cloudflarestream.com/in1/manifest/video.m3u8',
      recording: true,
    });
  });

  it('creates an input that does not record', async () => {
    const { fetcher, calls } = recorder([
      json({ ...resource, playback: undefined, recording: { mode: 'off' } }),
    ]);
    const input = await realStream(env, fetcher).createInput('scorebug:t:camera', {
      record: false,
    });
    expect(calls[0]!.body).toMatchObject({ recording: { mode: 'off' } });
    expect(input).toMatchObject({ playbackUrl: null, recording: false });
  });

  it('switches recording with a PUT', async () => {
    const { fetcher, calls } = recorder([json(resource)]);
    const input = await realStream(env, fetcher).setRecording('u', true);
    expect(calls[0]).toEqual({
      url: `${base}/live_inputs/u`,
      method: 'PUT',
      body: { recording: { mode: 'automatic' } },
    });
    expect(input?.recording).toBe(true);
  });

  it('deletes every recording of an input; one already gone counts', async () => {
    const { fetcher, calls } = recorder([
      json([{ uid: 'v1' }, { uid: 'v2' }]),
      new Response(null, { status: 200 }),
      new Response('{}', { status: 404 }),
    ]);
    await expect(realStream(env, fetcher).deleteRecordings('u')).resolves.toEqual({
      deleted: 2,
      pending: 0,
    });
    expect(calls.map(({ method, url }) => `${method} ${url}`)).toEqual([
      `GET ${base}/live_inputs/u/videos`,
      `DELETE ${base}/v1`,
      `DELETE ${base}/v2`,
    ]);
  });

  it('skips a recording still in progress and counts a 409 as pending', async () => {
    const { fetcher, calls } = recorder([
      json([
        { uid: 'v1', status: { state: 'live-inprogress' } },
        { uid: 'v2', status: { state: 'ready' } },
        { uid: 'v3', status: { state: 'ready' } },
        { uid: 'v4', status: { state: 'ready' } },
      ]),
      new Response('{}', { status: 409 }),
      new Response('{}', { status: 404 }),
      new Response(null, { status: 200 }),
    ]);
    await expect(realStream(env, fetcher).deleteRecordings('u')).resolves.toEqual({
      deleted: 2,
      pending: 2,
    });
    expect(calls.map(({ method, url }) => `${method} ${url}`)).toEqual([
      `GET ${base}/live_inputs/u/videos`,
      `DELETE ${base}/v2`,
      `DELETE ${base}/v3`,
      `DELETE ${base}/v4`,
    ]);
  });

  it('carries on past a failed delete, then reports it', async () => {
    const { fetcher, calls } = recorder([
      json([{ uid: 'v1' }, { uid: 'v2' }]),
      new Response('{}', { status: 500 }),
      new Response(null, { status: 200 }),
    ]);
    await expect(realStream(env, fetcher).deleteRecordings('u')).rejects.toThrow(
      'stream_unavailable',
    );
    expect(calls).toHaveLength(3);
  });

  it('has no poster URL for a malformed playback URL', () => {
    expect(posterUrl('not a url', 360)).toBeNull();
    expect(posterUrl('https://customer-x.cloudflarestream.com/', 360)).toBeNull();
  });

  it('builds a poster URL from the playback URL', () => {
    expect(posterUrl('https://customer-x.cloudflarestream.com/abc/manifest/video.m3u8', 630)).toBe(
      'https://customer-x.cloudflarestream.com/abc/thumbnails/thumbnail.jpg?height=630',
    );
  });
});

describe('persistent inputs', () => {
  it('names persistent inputs per team and kind', () => {
    expect(teamInputName('t1', 'camera')).toBe('scorebug:t1:camera');
    expect(parseInputName('scorebug:t1:view')).toEqual({ teamId: 't1', kind: 'view' });
    expect(parseInputName('scorebug:t1:game-9')).toEqual({ teamId: 't1', kind: null });
    expect(parseInputName('scorebug:t1')).toBeNull();
    expect(parseInputName('scorebug:t1:view:x')).toBeNull();
    expect(parseInputName('other:t1:view')).toBeNull();
    expect(parseInputName(null)).toBeNull();
  });

  it('the sweep keeps persistent inputs and deletes leftovers', async () => {
    const fakes = resetFakes();
    const twoHoursAgo = Date.now() - 2 * 60 * 60 * 1000;
    const camera = fakes.stream.add(teamInputName('t1', 'camera'), twoHoursAgo);
    const view = fakes.stream.add(teamInputName('t1', 'view'), twoHoursAgo);
    const leftover = fakes.stream.add('scorebug:t1:game-9', twoHoursAgo);
    const swept: string[] = [];
    // The team object reports what it keeps; Task 3 makes that the persistent inputs.
    const team = {
      getByName: (teamId: string) => ({
        sweep: async () => {
          swept.push(teamId);
          return { inputs: [camera, view] };
        },
      }),
    };
    const result = await sweep({ ...workerEnv, TEAM: team } as unknown as Env, {
      stream: fakes.stream,
      youtube: fakes.youtube,
    });
    expect(swept).toEqual(['t1']);
    expect(fakes.stream.deleted).toEqual([leftover]);
    expect([...fakes.stream.inputs.keys()].sort()).toEqual([camera, view].sort());
    expect(result).toMatchObject({ teams: 1, deletedInputs: 1, failedTeams: 0 });
  });
});
