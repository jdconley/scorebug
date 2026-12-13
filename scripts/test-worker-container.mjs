import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { chmod, mkdir, mkdtemp, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { command } from './media-tools.mjs';
import { cancellation } from './cancellation.mjs';

const image = process.argv[2];
assert.ok(image && !image.startsWith('-'), 'Supply a built worker image name');
const name = `scorebug-worker-image-${randomUUID()}`;
const checkCancellation = cancellation();
const artifactRoot = fileURLToPath(new URL('../artifacts/qa/', import.meta.url));
/** Runs docker; returns stdout, or stdout and stderr together with `{ stderr: true }`. */
async function docker(args, label, timeout = 30_000, { stderr = false } = {}) {
  checkCancellation();
  const result = await command('docker', args, timeout);
  if (!result.ok) {
    await mkdir(artifactRoot, { recursive: true });
    const artifact = await mkdtemp(join(artifactRoot, 'worker-container-failure-'));
    await chmod(artifact, 0o700);
    await writeFile(
      join(artifact, 'diagnostic.json'),
      JSON.stringify({ label, ...result }, null, 2),
      { mode: 0o600 },
    );
    assert.fail(`${label} failed; private diagnostic: ${artifact}`);
  }
  return stderr ? result.stdout + result.stderr : result.stdout;
}
try {
  await docker(
    [
      'run',
      '-d',
      '--name',
      name,
      '--network',
      'none',
      // Run unprivileged: bundled fonts and assets must be readable.
      '--user',
      '1000:1000',
      '--cap-drop',
      'ALL',
      '--security-opt',
      'no-new-privileges:true',
      '-e',
      'CONTROL_PLANE_URL=http://127.0.0.1:9',
      '-e',
      'HOME_TOKEN=qa-home-token-not-production',
      image,
    ],
    'worker container startup',
  );
  let started = false;
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    assert.equal(
      (await docker(['inspect', '--format', '{{.State.Running}}', name], 'container state')).trim(),
      'true',
    );
    // Warnings (control_unavailable) go to stderr.
    const logs = await docker(['logs', name], 'worker logs', 30_000, { stderr: true });
    if (logs.includes('worker_started') && logs.includes('control_unavailable')) {
      started = true;
      break;
    }
    await delay(200);
  }
  assert.ok(started, 'Compiled worker did not start and report unavailable control');
  // Run the compiled media engine inside the final image (no network): a lavfi clip as the
  // camera, a match scene for 4 s, then a between scene for 2 s, encoded to an FLV file.
  const program = `
    import assert from 'node:assert/strict';
    import { execFile } from 'node:child_process';
    import { promisify } from 'node:util';
    import { writeFile } from 'node:fs/promises';
    import { setTimeout as delay } from 'node:timers/promises';
    import { CameraSource } from './apps/home-daemon/dist/media/camera-source.js';
    import { Compositor } from './apps/home-daemon/dist/media/compositor.js';
    import { deadTimeBackground } from './apps/home-daemon/dist/media/dead-time.js';
    import { Encoder } from './apps/home-daemon/dist/media/encoder.js';
    import { planFrame } from './apps/home-daemon/dist/media/scene.js';
    import { renderLayer } from './apps/home-daemon/dist/team-worker.js';
    import { createLogger } from './apps/home-daemon/dist/logger.js';
    const exec = promisify(execFile);
    const protocols = await exec('ffmpeg', ['-hide_banner', '-protocols']);
    assert.match(protocols.stdout, /^\\s+rtmps\\s*$/m);
    // The camera: longer than the run, so it is connected for the whole match scene.
    await exec('ffmpeg', ['-v','error','-f','lavfi','-i','testsrc2=size=1280x720:rate=30',
      '-f','lavfi','-i','sine=sample_rate=48000','-t','8','-c:v','libx264','-preset','ultrafast',
      '-c:a','aac','-f','flv','/tmp/camera.flv']);
    // Pace the file like a live camera.
    await writeFile('/tmp/ffmpeg-paced', '#!/bin/sh\\nexec ffmpeg -re "$@"\\n', { mode: 0o700 });
    const size = { width: 1280, height: 720, fps: 30 };
    const match = { kind: 'match', revision: 1, overlay: { style: 'bar', label: null, bestOf: 3,
      teams: { home: { name: 'Home', shortName: 'HOM', color: '#1D4ED8' },
               away: { name: 'Away', shortName: 'AWY', color: '#F97316' } },
      score: { home: 18, away: 15, set: 3, homeSets: 1, awaySets: 1 },
      completedSets: [], serving: null } };
    const between = { kind: 'between', showCamera: false, card: { kind: 'next',
      title: 'Home vs Away', scheduledAt: null, detail: 'Court 3' } };
    // Rendered in-image with the bundled font (the image has no system fonts).
    const layers = { match: await renderLayer(match, size, Date.now()),
      between: await renderLayer(between, size, Date.now()) };
    let scene = match;
    const log = createLogger('warn');
    const camera = new CameraSource({ url: () => '/tmp/camera.flv', size,
      ffmpegPath: '/tmp/ffmpeg-paced', log });
    // The FLV the encoder would push over RTMPS, written to a file to inspect.
    const encoder = new Encoder({ publishUrl: '/tmp/output.flv', size, bitrateKbps: 3000, log });
    const compositor = new Compositor({ size: { width: 1280, height: 720 }, fps: 30, camera, encoder,
      background: deadTimeBackground(size), plan: () => planFrame(scene, camera.connected),
      layer: () => layers[scene.kind], log });
    camera.start(); encoder.start(); compositor.start();
    let cameraShown = false;
    for (let at = 0; at < 40; at++) { await delay(100); cameraShown ||= camera.connected; }
    scene = between;
    // Output time of the switch: the compositor writes frame k at k/30 s after its start.
    const switched = compositor.written / 30;
    await delay(2000);
    compositor.stop();
    await Promise.all([camera.stop(), encoder.stop()]);
    assert.ok(cameraShown, 'camera never connected during the match scene');
    assert.ok(compositor.written >= 170, 'compositor wrote ' + compositor.written + ' frames');
    const path = '/tmp/output.flv';
    const probe = JSON.parse((await exec('ffprobe', ['-v','error','-show_streams','-of','json',path])).stdout);
    assert.ok(probe.streams.some(s => s.codec_name === 'h264' && s.width === 1280 && s.height === 720));
    assert.ok(probe.streams.some(s => s.codec_name === 'aac'));
    await exec('ffmpeg', ['-v','error','-xerror','-i',path,'-map','0:v:0','-map','0:a:0','-f','null','-']);
    const gray = async (position, crop) => (await exec('ffmpeg', ['-v','error',...position,'-i',path,
      '-vf','crop=' + crop + ',format=gray','-frames:v','1','-f','rawvideo','-'],
      { encoding: 'buffer', maxBuffer: 16 << 20 })).stdout;
    const bright = (pixels) => [...pixels].filter(v => v > 200).length;
    // Bar style score box at 720p: 1080p (432..528, 76..156) scaled by 2/3; flat light gray.
    const box = '40:30:300:56';
    // The Next card at 720p (320,506 640x134): its title is light text on the dark panel.
    const card = '640:134:320:506';
    const first = [];
    const rally = ['-ss', (switched - 0.5).toFixed(2)];
    assert.ok(bright(await gray(rally, '1280:480:0:0')) > 10000, 'camera missing after priming');
    // Just after the switch the screensaver is still fading in from ink, so it is dark and fixed.
    const fading = ['-ss', (switched + 0.25).toFixed(2)];
    const last = ['-sseof', '-0.5'];
    const end = ['-sseof', '-0.1'];
    assert.ok(bright(await gray(first, box)) > 600, 'scorebug missing in the first second');
    assert.ok(bright(await gray(fading, box)) < 20, 'scorebug still shown between matches');
    assert.ok((await gray(fading, '1280:480:0:0')).every(v => v < 80), 'camera shown between matches');
    assert.ok(bright(await gray(last, card)) > 800, 'Next card missing in the last second');
    // Then the compiled screensaver (render threads, sprites, fonts) paints and moves.
    const late = await gray(last, '1280:480:0:0');
    const later = await gray(end, '1280:480:0:0');
    assert.ok(late.some(v => v > 120), 'screensaver never painted');
    assert.ok(late.some((v, at) => Math.abs(v - later[at]) > 8), 'screensaver not moving');
    console.log('compiled_media_decoded');
  `;
  const result = await docker(
    ['exec', name, 'node', '--input-type=module', '-e', program],
    'compiled media engine',
    60_000,
  );
  assert.ok(result.includes('compiled_media_decoded'));
  await docker(['stop', '-t', '5', name], 'graceful container stop');
  assert.equal(
    (await docker(['inspect', '--format', '{{.State.ExitCode}}', name], 'container exit')).trim(),
    '0',
  );
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
} finally {
  if (!(await command('docker', ['rm', '-f', name], 30_000)).ok) {
    console.error(`Owned worker container cleanup failed: ${name}`);
    process.exitCode = 1;
  }
}
if (!process.exitCode)
  console.log(
    'PASS: final worker image starts, compiled media engine composes camera, scorebug, Next card and screensaver to H.264/AAC, and container stops cleanly; owned container removed.',
  );
