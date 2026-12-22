# Scorebug Live

Volleyball streaming built for tournament day. Start one stream in the morning and it runs through
every match, even when the gym's signal drops. Families keep one
[scorebug.live](https://scorebug.live) link all season.

- **One stream, all day.** It outlives matches, dropped signals and a change of camera phone, for up
  to 14 hours. Viewers never reload.
- **The signal drops, you stay on.** The iPhone resends what the network loses and lowers the
  quality. Without a camera, the server holds the picture, keeps the score going and waits.
- **Mic's off, show's on.** Between matches the camera and sound go off, and viewers get the next
  match over original screensavers. The volleyball can hit the corner.
- **Every match saves itself** to Photos as its own video, with no scoreboard, connected or not.
- **One person can run it** from an iPhone on a tripod and an Apple Watch, or with a second phone.
- **Paste the link, get the schedule.** An AI agent adds your matches through
  [scorebug.live/mcp](https://scorebug.live/mcp).

## Status

Scorebug Live is on the [App Store](https://apps.apple.com/us/app/scorebug-live/id6835267544) in
the US. It's free to download, and scoring, recording and watching are free. Every team gets one
free trial stream; after that, streaming needs a [plan](https://scorebug.live/pricing). Create or
join a team without signing in. Sign in with Apple or Google to keep your teams across devices.

## How it works

```text
iPhone (film + record) ──SRT──▶ Stream camera input ──RTMPS──▶ team container (compositor + FFmpeg) ──RTMPS──▶ Stream view input ──▶ team page + optional YouTube
iPhone / second phone scoring ──HTTPS──▶ Cloudflare Worker (Hono + D1) ──▶ team Durable Object
Watch ◀──WatchConnectivity──▶ paired iPhone
```

- **iPhone app** (`ios/`): keeps the schedule, scores, films, records each match to the
  phone and publishes the video over SRT. Recording never depends on the network.
- **Worker** (`apps/control-plane`): a Cloudflare Worker that handles accounts,
  teams, YouTube channels, the schedule and scoring. Each team has a Durable Object that
  holds its matches and its stream.
- **Cloudflare Stream** takes in the phone's video. Each team has two persistent live inputs:
  `camera` (the phone's video) and `view` (the finished stream for the team page and optional YouTube broadcast).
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
marketing/            Launch film and social media kit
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
