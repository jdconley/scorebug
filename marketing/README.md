# Marketing

The launch film and the social media kit. Everything is drawn from code, so a new score, line or
size is an edit and a rebuild.

- [message.md](message.md) is what we say about Scorebug and where each claim is true. Start there:
  the site, the store listing and everything here follow it.
- `film/` is the 37-second film in three shapes: `wide` (1920×1080: website, YouTube, X), `tall`
  (1080×1920: Reels, TikTok, Shorts, Stories) and `feed` (1080×1350: Instagram, Facebook, LinkedIn).
- `kit/` has the profile pictures, covers and post graphics, and [captions.md](kit/captions.md) with
  the words to go with them.

## What's real

The scoreboards come from the stream's own renderer (`apps/home-daemon`). The iPhone screen is the
App Store preview recording of the app. The screen between matches is the stream's own screensaver
and Next card, corner hit included. The Apple Watch and the status pill are redrawn to match the app
so they follow the film. The gym is the same generated, empty gym
as the store listing, and there are no real people or teams. `film/music.py` synthesises the music
and sounds, so nothing needs a licence. The brand rules are in
[ios/AppStore/README.md](../ios/AppStore/README.md#brand).

## Rebuild

Needs Google Chrome, FFmpeg, ImageMagick 7, uv and `pnpm install`. Playwright drives Chrome and
isn't a dependency of the repo, so install it anywhere and point to it:

```sh
mkdir -p /tmp/film-tools && (cd /tmp/film-tools && npm init -y && npm install playwright-core)
PLAYWRIGHT_DIR=/tmp/film-tools marketing/film/build.sh artifacts/launch-kit
```

It takes about three minutes and writes the films and `images/` to `artifacts/launch-kit`, which git
ignores. It also updates the website's film, home page clips and share card in
`apps/control-plane/public/media`. Add `wide`, `tall` or `feed` to render only those.
To preview while editing, the build's files can be served from any static server: open
`film.html?play` or a single frame with `film.html?t=12.5&format=tall`.
