# Scorebug

Live-stream a youth volleyball team's day to YouTube, with the score on the video, from
one iPhone in the stands.

Your team has a schedule and one stream. The iPhone films, keeps a clean recording of each
match on the phone (saved to Photos), and streams the video to
[scorebug.live](https://scorebug.live). You keep score on that phone, on its paired Apple Watch,
or on a second phone. The server draws the score on the video and sends it to your team's
YouTube channel.

## Status

Scorebug is a free service at [scorebug.live](https://scorebug.live), open to anyone
with a Google account. The iPhone app is headed to the App Store; until then, builds
go to an internal TestFlight group.

The full path works in production: connect a YouTube channel once, add the day's matches,
start the stream, press the shutter, and the stream appears on YouTube with the score drawn on
it.

## How it works

```text
iPhone (film + record) ──SRT──▶ Stream camera input ──RTMPS──▶ team container (compositor + FFmpeg) ──RTMPS──▶ Stream view input ──▶ YouTube
iPhone / second phone scoring ──HTTPS──▶ Cloudflare Worker (Hono + D1) ──▶ team Durable Object
Watch ◀──WatchConnectivity──▶ paired iPhone
```

- **iPhone app** (`ios/`): keeps the schedule, scores, films, records each match to the
  phone and publishes the video over SRT. Recording never depends on the network.
- **Worker** (`apps/control-plane`): a Cloudflare Worker that handles accounts,
  teams, YouTube channels, the schedule and scoring. Each team has a Durable Object that
  holds its matches and its stream.
- **Cloudflare Stream** takes in the phone's video. Each team has two persistent live inputs:
  `camera` (the phone's video) and `view` (the finished stream, which Stream sends to YouTube).
- **Team container** (`apps/home-daemon`): a Cloudflare Container that runs while the team's
  stream does. It pulls the camera from Stream, draws the score or the next match on every
  frame, and pushes the result to the `view` input. It stops when the stream ends.

An AI agent can fill the schedule too: Claude or Muse connects to the MCP server at
`https://scorebug.live/mcp`, signs in with Apple or Google, and adds a team's matches from a
tournament link (Settings → AI agent in the app has the steps).

See [docs/architecture.md](docs/architecture.md) for details and
[docs/api.md](docs/api.md) for the HTTP API and the agent API.

## Repository layout

```text
ios/                  iPhone and Apple Watch apps (filming, recording, scoring)
apps/control-plane/   API: the Cloudflare Worker (Hono, D1, Durable Objects)
apps/home-daemon/     Team stream worker: the container that composes the video and the score
packages/protocol/    Shared TypeScript contracts and JSON fixtures
vendor/HaishinKit/    Pinned HaishinKit streaming library for the iPhone app
scripts/              Contract and container tests run in CI
docs/                 Architecture, API, development and field-test guides
```

## Develop

Requires Node 22.13+, pnpm 9.15.0, Docker, and FFmpeg with SRT, H.264 and AAC support.
The iPhone apps need Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
pnpm install --frozen-lockfile
pnpm test
```

Run the Worker locally:

```sh
cp apps/control-plane/.dev.vars.example apps/control-plane/.dev.vars
pnpm --filter @scorebug/control-plane dev:worker          # http://localhost:8787
```

See [docs/development.md](docs/development.md) for local sign-in, going live, and
the tests, and [ios/README.md](ios/README.md) for building the apps.

## Contributing

Issues and pull requests are welcome. CI runs the TypeScript tests and the team stream
container image on every pull request, and the iPhone and Watch builds on pull requests that
touch `ios/`.

## License

[MIT](LICENSE) © Conley Chaos LLC.

Vendored [HaishinKit](vendor/HaishinKit/LICENSE.md) keeps its own license (BSD
3-Clause).

To report a vulnerability, see [SECURITY.md](SECURITY.md).
