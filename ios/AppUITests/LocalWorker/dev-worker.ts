// Simulator QA only (ios/README.md): the real Worker app with a stand-in Google that signs in as
// whoever POST /dev/identity names, the Worker tests' in-memory YouTube, Stream and match
// container, and no App Attest check (the Simulator can't attest). Never deployed: it has its
// own wrangler config.
import { FakeStream } from '../../../apps/control-plane/test-worker/fake-media.js';
import { createWorkerApp } from '../../../apps/control-plane/src/worker/app.js';
import type { DeviceAttestation } from '../../../apps/control-plane/src/worker/app-attest.js';
import type { Env } from '../../../apps/control-plane/src/worker/env.js';
import type { GoogleOAuth } from '../../../apps/control-plane/src/worker/google.js';
import { WORKER_TOKEN } from '../../../apps/control-plane/src/worker/team-stream.js';
import {
  MEMBER_HEADER,
  ROLE_HEADER,
  TEAM_HEADER,
} from '../../../apps/control-plane/src/worker/team-object.js';
export { TeamObject } from '../../../apps/control-plane/src/worker/team-object.js';
export { WorkerApi } from '../../../apps/control-plane/src/worker/worker-api.js';

// DEV_PUBLISH_URL (a wrangler var) points the app's SRT publish at a listener on this Mac, like
// `srt-live-transmit "srt://:9000?mode=listener" file://con > /dev/null`, so Go Live really goes
// live for screenshots. Empty: the fake Stream's unreachable URL. DEV_PLAYBACK_URL likewise points
// the view input's HLS at a real manifest, so the team page plays real video.
let publishUrl = '';
let playbackUrl = '';
const createInput = FakeStream.prototype.createInput;
FakeStream.prototype.createInput = async function (
  name: string,
  options: Parameters<typeof createInput>[1],
) {
  const input = await createInput.call(this, name, options);
  return {
    ...input,
    ...(publishUrl ? { publishUrl } : {}),
    ...(playbackUrl && name.endsWith(':view') ? { playbackUrl } : {}),
  };
};

let email = 'jd@example.com';
let name = 'JD Conley';
const youtubeScope = 'https://www.googleapis.com/auth/youtube';

const google: GoogleOAuth = {
  authorizeUrl(p) {
    // Straight back to the Worker's callback, as if the person approved everything.
    const url = new URL(p.redirectUri);
    url.searchParams.set('state', p.state);
    url.searchParams.set('code', 'dev-' + Date.now());
    return url.toString();
  },
  async exchange() {
    return {
      identity: { sub: 'sub-' + email, email, emailVerified: true, name, picture: null },
      refreshToken: null,
      scopes: ['openid', 'email', 'profile'],
    };
  },
  async exchangeForRefreshToken() {
    // FakeYouTube accepts refresh tokens that start with "refresh-".
    return { refreshToken: 'refresh-' + email, scopes: ['openid', 'email', 'profile', youtubeScope] };
  },
  async revoke() {},
};

/** Any device account: Debug Simulator builds send a random key ID and no real attestation. */
const attestation: DeviceAttestation = { async verify() {} };

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext) {
    const dev = env as Env & { DEV_PUBLISH_URL?: string; DEV_PLAYBACK_URL?: string; DEV_MEDIA_ORIGIN?: string };
    publishUrl = dev.DEV_PUBLISH_URL ?? '';
    playbackUrl = dev.DEV_PLAYBACK_URL ?? '';
    const url = new URL(request.url);
    if (url.pathname === '/dev/identity' && request.method === 'POST') {
      const body = (await request.json()) as { email: string; name?: string };
      email = body.email;
      name = body.name ?? body.email.split('@')[0];
      return new Response('ok');
    }
    // The stand-in container's status report (WorkerStatusReport), so a tour can show a
    // healthy stream: POST /dev/teams/<teamId>/worker-status.
    const status = url.pathname.match(/^\/dev\/teams\/([^/]+)\/worker-status$/);
    if (status && request.method === 'POST') {
      const result = await env.TEAM.getByName(status[1]).workerApi(
        'POST',
        '/v1/worker/status',
        `Bearer ${WORKER_TOKEN}`,
        await request.text(),
      );
      return new Response(result.body || null, { status: result.status });
    }
    // A camera frame for the scorer preview and Watch shots: POST /dev/teams/<teamId>/frame with a
    // JPEG body. A stand-in phone claims the camera and uploads it (frames go stale after 10 s).
    const frame = url.pathname.match(/^\/dev\/teams\/([^/]+)\/frame$/);
    if (frame && request.method === 'POST') {
      const team = env.TEAM.getByName(frame[1]);
      const headers = {
        [MEMBER_HEADER]: 'dev-camera',
        [ROLE_HEADER]: 'owner',
        [TEAM_HEADER]: frame[1],
        'content-type': 'application/json',
      };
      const claimed = await team.fetch('http://team/v1/camera', {
        method: 'POST',
        headers,
        body: JSON.stringify({ deviceId: 'dev-camera', deviceName: 'Test camera' }),
      });
      const { epoch } = (await claimed.json()) as { epoch: number };
      return team.fetch(`http://team/v1/camera/frame?deviceId=dev-camera&epoch=${epoch}`, {
        method: 'PUT',
        headers: { ...headers, 'content-type': 'image/jpeg' },
        body: await request.arrayBuffer(),
      });
    }
    // DEV_MEDIA_ORIGIN serves a local HLS and its poster through this Worker, so the player's CSP
    // ('self') allows them: a folder with dev/manifest/video.m3u8 and dev/thumbnails/thumbnail.jpg
    // behind `python3 -m http.server`, and DEV_PLAYBACK_URL=<this Worker>/dev/manifest/video.m3u8.
    if (dev.DEV_MEDIA_ORIGIN && request.method === 'GET' && /^\/dev\/(manifest|thumbnails)\//.test(url.pathname)) {
      return fetch(`${dev.DEV_MEDIA_ORIGIN}${url.pathname}`);
    }
    return createWorkerApp({ env, google, attestation }).fetch(request, env, ctx);
  },
};
