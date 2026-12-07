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
      output size. It restarts a second after it fails and follows camera URL changes, so a
      phone that drops off or is replaced just shows as "absent".
    - **Compositor.** A 30 fps clock in Node. Each frame is the camera (or the dead-time
      background when the camera is absent, or hidden between matches) with the overlay
      alpha-blended on top. Sound is the camera's while a match is on air with the camera shown,
      otherwise silence. The dead-time background is the screensaver (`src/screensaver/`):
      riffs on classic screensavers, painted a few frames ahead on two worker threads that stop
      when the camera is back. `pnpm --filter @scorebug/home-daemon render-screensaver` renders
      clips of it for review and, with `--realtime`, measures its CPU next to a real encode.
    - **Encoder.** An FFmpeg encoder that turns the frames and sound into H.264 and AAC and
      publishes FLV over RTMPS. It restarts only if it exits or stalls for 15 s.
- Every scene change waits `SCORE_DELAY_MS`, so the scorebug lines up with the camera's delay.
  The overlay is rendered with resvg only when what it draws changes (a new score, a new card,
  or the card's minute countdown), never per frame.
- Every 2 s the worker reports to the team object (`POST /v1/worker/status`): the output state
  (`starting`, `live` or `retrying`), whether the camera is connected, and frames encoded. The
  first live report makes the stream live. Once a minute it logs `team_stream_stats` with the
  frames dropped by the encoder and skipped by the compositor.
- If the team object is unreachable, the worker logs `control_unavailable` and keeps streaming.

Logs never contain media URLs or stream keys.

## Configuration

All settings are environment variables, validated at startup by `src/config.ts`. The team object
sets them when it starts the container (`containerEnv` in
`apps/control-plane/src/worker/team-stream.ts`).

| Variable            | Container value                                 | Purpose                                                        |
| ------------------- | ----------------------------------------------- | -------------------------------------------------------------- |
| `CONTROL_PLANE_URL` | `http://api.internal/`                          | The team object's worker API (`http:` or `https:`)             |
| `HOME_TOKEN`        | A fixed placeholder                             | Bearer token, at least 16 characters                           |
| `VIDEO_PROFILE`     | The control plane's `VIDEO_PROFILE` (`1080p30`) | Output size and bitrate, see below                             |
| `SCORE_DELAY_MS`    | The control plane's `SCORE_DELAY_MS` (`3000`)   | Hold each scene change this long to line up with delayed video |
| `LOG_LEVEL`         | `info`                                          | `debug`, `info`, `warn` or `error`                             |
| `FFMPEG_PATH`       | Unset (`ffmpeg` from `PATH`)                    | FFmpeg executable; tests and local runs point it elsewhere     |

Unset, they fall back to `VIDEO_PROFILE=1080p30`, `SCORE_DELAY_MS=3000` and `LOG_LEVEL=info`.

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
