#!/bin/bash
# scripts/build-site-media.sh <raw-watch-dir> <app-preview.mp4>
# The website's images and video, into apps/control-plane/public/media (served as static assets):
#   watch.{webp,png}   the Watch scoring screen from ios/AppStore/capture-watch.sh
#   style-*.{webp,jpg} the scorebug styles over the gym, drawn by the match container's renderer
#   app.mp4 + .jpg     the App Store preview (ios/AppStore/preview.sh), silent, for the page
# The film, signal, between, court and og-home files come from marketing/film/build.sh.
# Needs ffmpeg, cwebp and ImageMagick 7.
set -euo pipefail
WATCH=$1; PREVIEW=$2
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/apps/control-plane/public/media"
TMP=$(mktemp -d)
mkdir -p "$OUT"


image() { # <src> <name> <display-width>
  local name=$2 width=$3
  for scale in 1 2; do
    local suffix=""; [ $scale = 2 ] && suffix="@2x"
    magick "$1" -resize "$((width * scale))x" -strip "$TMP/$name$suffix.png"
    cwebp -quiet -q 82 "$TMP/$name$suffix.png" -o "$OUT/$name$suffix.webp"
    magick "$TMP/$name$suffix.png" -quality 80 "$OUT/$name$suffix.jpg"
  done
}
magick "$WATCH/score.png" -strip "$OUT/watch.png"; cwebp -quiet -q 85 "$OUT/watch.png" -o "$OUT/watch.webp"

pnpm --dir "$ROOT" --filter @scorebug/home-daemon render-scorebug "$TMP/overlay" --media >/dev/null
for style in bar lowerThird setCard; do
  magick "$ROOT/ios/AppStore/gym.jpg" -resize 1920x1080! "$TMP/overlay/style-$style.png" -composite "$TMP/style-$style.png"
  image "$TMP/style-$style.png" "style-$style" 320
done

ffmpeg -v error -y -i "$PREVIEW" -an -vf "scale=1280:-2" -c:v libx264 -preset slow -crf 26 -movflags +faststart "$OUT/app.mp4"
ffmpeg -v error -y -ss 1 -i "$OUT/app.mp4" -frames:v 1 -q:v 4 "$OUT/app.jpg"
du -sh "$OUT"; ls "$OUT"
