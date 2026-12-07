import { expect, it } from 'vitest';
import { realYouTube } from '../src/worker/youtube.js';

const env = { GOOGLE_CLIENT_ID: 'id', GOOGLE_CLIENT_SECRET: 'secret' };

function recorder(...bodies: unknown[]) {
  const calls: { url: string; body: any }[] = [];
  const fetcher = (async (url: URL, init: RequestInit) => {
    calls.push({ url: String(url), body: init.body ? JSON.parse(init.body as string) : null });
    return new Response(JSON.stringify(bodies.shift() ?? {}));
  }) as unknown as typeof fetch;
  return { fetcher, calls };
}

it('creates embeddable broadcasts', async () => {
  const { fetcher, calls } = recorder({ id: 'b1' });
  const broadcast = await realYouTube(env, fetcher).createBroadcast('access', {
    title: 'Wildcats',
    scheduledStartTime: '2026-12-07T10:00:00.000Z',
  });
  expect(broadcast.id).toBe('b1');
  expect(calls[0]!.body.contentDetails.enableEmbed).toBe(true);
});

it('maps a live stream to its RTMPS address and key', async () => {
  const { fetcher } = recorder({
    id: 's1',
    cdn: {
      ingestionInfo: {
        rtmpsIngestionAddress: 'rtmps://a.rtmps.youtube.com:443/live2',
        streamName: 'abcd-1234',
      },
    },
  });
  await expect(realYouTube(env, fetcher).createStream('access')).resolves.toEqual({
    id: 's1',
    ingestUrl: 'rtmps://a.rtmps.youtube.com:443/live2/abcd-1234',
    rtmpsUrl: 'rtmps://a.rtmps.youtube.com:443/live2',
    streamKey: 'abcd-1234',
  });
});
