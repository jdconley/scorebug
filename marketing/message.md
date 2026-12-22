# What we say

**Scorebug Live is built for tournament day.** You start one stream in the morning and it runs through
every match, whatever the gym's signal does. One parent can run all of it.

Lots of apps stream a match with a score on it. That's the least of what we do, so never lead with it.
Lead with what a tournament day needs. Describe what Scorebug does; don't name or rate other apps.

## The seven things

In this order. The first two carry every headline.

| Say                                   | What it means                                                                                                                                                                                                                                                 | Where it's true                                                        |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| **One stream, all day.**              | Start once. The stream runs through every match for up to 14 hours, and an owner can extend it. Families keep one link for the season and never have to reload for the next match.                                                                            | `team-stream.ts` (`MAX_STREAM_MS`), `slug.ts`                          |
| **The signal drops. You stay on.**    | The iPhone resends what a bad network loses and lowers the quality before the picture breaks up. If it drops out completely, viewers stay connected: the last picture holds for up to 10 seconds, the score keeps going, and the camera comes back by itself. | `stream.ts` (`SRT_LATENCY_MS`), `QualityLadder.swift`, `compositor.ts` |
| **Mic's off. Show's on.**             | Between matches the camera and the sound go off by themselves. Viewers get who plays next over a bouncing volleyball. Yes, it can hit the corner.                                                                                                             | `scene.ts`, `next-card.ts`, `screensaver/`                             |
| **Every match saves itself.**         | Each match lands in Photos as its own video when it ends, named by date, time and teams, with no scoreboard on it. Recording doesn't need a connection.                                                                                                       | `RecordingName.swift`, `FilmModel.swift`                               |
| **One person can run it.**            | Put the iPhone up high, then score and check the camera's view from an Apple Watch or a second phone. Points scored offline sync when you're back.                                                                                                            | `WatchStreamView.swift`, `OperationLog.swift`                          |
| **Paste the link, get the schedule.** | Give Claude or another AI agent the tournament link. It adds your team's matches.                                                                                                                                                                             | `agent-mcp.ts`, `AgentConnectView.swift`                               |
| **No one has to sign up.**            | Create a team without signing in. Families watch in a browser with no app, account or fee.                                                                                                                                                                    | `WelcomeView.swift`, `team-page.ts`                                    |

Also true, for the right reader: another phone can take over as the camera mid-day; the code is open
source; YouTube is an optional second place to broadcast.

## Keep it honest

- Don't promise a stream that never drops, or quote uptime. Say what happens when the signal does.
- "All day" needs a plan. The free first stream is 720p and runs up to 6 hours.
- It's free to download, score, record and watch. Streaming after the first one needs a plan, so
  never say "free streaming".
- Only adults create teams, film and stream.
- Without YouTube, families see our own player. With a channel connected, the same link shows YouTube.
