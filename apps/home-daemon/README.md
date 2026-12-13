# Team stream worker

The team stream worker (package `@scorebug/home-daemon`) makes a team's live stream. While a
team's stream runs on scorebug.live, it runs in that team's Cloudflare Container. It pulls the
camera phone's feed from Cloudflare Stream, composes every output frame itself (the camera or a
dead-time background, then the scorebug or the "Next" card) and pushes one RTMPS stream to the
team's `view` input. Stream simulcasts that input to the team's YouTube broadcast.

The output never restarts for a point, a new match or a lost camera: one encoder runs from
stream start to stream end. The worker only makes outbound connections.

## The container

`wrangler deploy` builds the image from this package's `Dockerfile` and deploys it with the
control plane (`containers` in `apps/control-plane/wrangler.jsonc`).

The team's Durable Object starts the container when the team's stream starts and destroys it
when the stream ends (`apps/control-plane/src/worker/team-stream.ts`). Outbound HTTP to
`api.internal` is intercepted and routed to the team's Durable Object, so the container holds no
credential: its `HOME_TOKEN` is a fixed placeholder that the intercept makes irrelevant. Stream
is reached directly.

## How it works

Every 500 ms the worker asks the team object for its stream (`GET /v1/worker/state` with
`Authorization: Bearer $HOME_TOKEN`). The answer is null unless the stream is starting or live;
otherwise it names the stream, the camera's RTMPS playback URL (or none), the `view` input's
RTMPS ingest URL and the scene: a match's scorebug, or the card shown between matches.

- On the first stream it starts three parts, which run until the answer goes null or names
  another stream:
    - **Camera source.** An FFmpeg decoder that turns the camera into raw frames and sound at the
      output size. It normalizes both tracks to time zero, then a 2 s jitter buffer feeds
      one frame and its matching sound to each output tick. After failure the decoder retries once at least
      a second has elapsed and queued video has drained. URL changes take effect immediately.
      A lost or replaced phone shows as "absent".
    - **Compositor.** A 30 fps clock in Node. Each frame is the camera (or the dead-time
      background when the camera is absent, or hidden between matches) with the overlay
      alpha-blended on top. Sound is the camera's while a match is on air with the camera shown,
      otherwise silence. The dead-time background is the screensaver (`src/screensaver/`):
      riffs on classic screensavers, painted a few frames ahead on two worker threads that stop
      when the camera is back. `pnpm --filter @scorebug/home-daemon render-screensaver` renders
      clips of it for review and, with `--realtime`, measures its CPU next to a real encode.
    - **Encoder.** An FFmpeg encoder that turns the frames and sound into H.264 and AAC and
      publishes FLV over RTMPS. It restarts only if it exits or stalls for 15 s.
- Every scene change waits `SCORE_DELAY_MS` plus the 2 s camera buffer (9 s by default).
  The overlay is rendered with resvg only when what it draws changes (a new score, a new card,
  or the card's minute countdown), never per frame.
- Every 2 s the worker reports to the team object (`POST /v1/worker/status`): the output state
  (`starting`, `live` or `retrying`), whether the camera is connected, and frames encoded. The
  first live report makes the stream live. Once a minute it logs `team_stream_stats` with the
  frames dropped by the encoder and skipped by the compositor. The same log includes
  `cameraPlayout` with the queued frame count (`buffered`) and cumulative counts of repeated
  frames, skipped frames, startup trims and frames with incomplete audio (`repeated`, `skipped`,
  `startupTrimmed`, `audioShort`). These count the decoder output consumed on every tick, even
  when the camera is hidden. They cannot detect duplicates already in the decoded signal.
- If the team object is unreachable, the worker logs `control_unavailable` and keeps streaming.

Logs never contain media URLs or stream keys.

## Camera jitter and latency

At 30 fps the worker starts playback with at least 61 frames, leaving 60 in reserve.
When audio arrives behind video, it keeps up to another 9 pictures (300 ms) to give the sound
a similar reserve. The score delay uses the nominal 2 s. If FFmpeg is
still flushing its initial backlog, the worker waits up to 500 ms for it to settle and
trims older frames before showing the first picture. A fixed pool of
76 queued pictures, one held frame and one assembly buffer uses about 231 MiB at 1080p.
On overflow the oldest queued frames are discarded. When the reserve runs out, the compositor
holds the last picture with silence.
After 2.5 seconds without a decoded frame the camera is absent and must refill the buffer.
During a match, the compositor can keep the last picture under the updating score for up to
10 seconds after playout stops, including through decoder retries and refill. After that the
screensaver takes over. Changing the camera URL or stopping the stream cancels the hold.
Audio uses the same frame index for each 1,600-sample interval, so a video skip or hold cannot
shift all subsequent sound. A source change flushes both tracks.

Run `pnpm --filter @scorebug/home-daemon exec tsx scripts/test-camera-jitter.ts` on a machine
that can encode and decode 1080p30 in real time. The 66-second loopback test batches a live
FLV feed for up to 1750 ms, adds the score and checks frame numbers and audio pulses after
encoding. The regular unit tests also simulate an hour of bursts up to 2 s and replay delivery
patterns modeled on the December 11 and 12 broadcasts.

## Configuration

All settings are environment variables, validated at startup by `src/config.ts`. The team object
sets them when it starts the container (`containerEnv` in
`apps/control-plane/src/worker/team-stream.ts`).

| Variable            | Container value                                 | Purpose                                                    |
| ------------------- | ----------------------------------------------- | ---------------------------------------------------------- |
| `CONTROL_PLANE_URL` | `http://api.internal/`                          | The team object's worker API (`http:` or `https:`)         |
| `HOME_TOKEN`        | A fixed placeholder                             | Bearer token, at least 16 characters                       |
| `VIDEO_PROFILE`     | The control plane's `VIDEO_PROFILE` (`1080p30`) | Output size and bitrate, see below                         |
| `SCORE_DELAY_MS`    | The control plane's `SCORE_DELAY_MS` (`7000`)   | Intake delay in ms, before the 2 s camera buffer           |
| `LOG_LEVEL`         | `info`                                          | `debug`, `info`, `warn` or `error`                         |
| `FFMPEG_PATH`       | Unset (`ffmpeg` from `PATH`)                    | FFmpeg executable; tests and local runs point it elsewhere |

Unset, they fall back to `VIDEO_PROFILE=1080p30`, `SCORE_DELAY_MS=7000` and `LOG_LEVEL=info`.

| Profile   | Canvas      | Video bitrate |
| --------- | ----------- | ------------- |
| `240p30`  | 426 × 240   | 350 kbps      |
| `360p30`  | 640 × 360   | 600 kbps      |
| `540p30`  | 960 × 540   | 1.5 Mbps      |
| `720p30`  | 1280 × 720  | 3 Mbps        |
| `1080p30` | 1920 × 1080 | 6 Mbps        |

There is no 4K profile: the camera phone sends 1080p at most, and a 4K canvas doesn't run in real
time on the standard-4 container (every preset saturated 4 vCPU and dropped frames).

The camera is scaled to the canvas keeping its aspect ratio, with padding. The output is 30 fps
with a keyframe every 2 seconds; sound is AAC at 128 kbps, 44.1 kHz.
