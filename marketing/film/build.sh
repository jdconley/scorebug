#!/bin/bash
# marketing/film/build.sh <out-dir> [wide tall feed]
# Renders the sizzle film, <out-dir>/scorebug-live-<format>.mp4 at 60 fps with sound, and the social
# graphics, <out-dir>/images. Also writes the website's share card (og-home.jpg) and, from the wide
# cut, its film.mp4 and film.jpg (apps/control-plane/public/media). See ../README.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; HERE="$ROOT/marketing/film"
mkdir -p "$1"; OUT="$(cd "$1" && pwd)"; shift
FORMATS=("${@:-wide}"); [ $# -eq 0 ] && FORMATS=(wide tall feed)
WORK=$(mktemp -d); PORT=${PORT:-8124}
mkdir -p "$WORK/assets/app"
cp "$HERE"/film.{html,css,js} "$HERE/ball.js" "$ROOT"/marketing/kit/kit.{html,js} "$WORK/"
MEDIA="$ROOT/apps/control-plane/public/media"
cp "$ROOT/ios/AppStore/gym.jpg" "$ROOT/ios/Resources/Fonts/BarlowCondensed-Bold.ttf" "$WORK/assets/"
cp "$ROOT/ios/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png" "$WORK/assets/icon.png"
# The real app filming a live set, from the App Store preview.
ffmpeg -v error -ss 1.7 -i "$ROOT/ios/AppStore/preview/iphone-preview.mp4" -frames:v 130 -vf fps=30 -q:v 2 "$WORK/assets/app/%03d.jpg"
pnpm --dir "$ROOT" --filter @scorebug/protocol build >/dev/null
pnpm --dir "$ROOT" --filter @scorebug/home-daemon exec tsx ../../marketing/film/assets.mts "$WORK/assets"
magick "$WORK/assets/bar-24-22.png" -crop 1040x476+64+60 +repage "$WORK/assets/bug.png"
uv run -q --with numpy python "$HERE/music.py" "$WORK/music.wav"

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK" >/dev/null 2>&1 &
trap "kill $!" EXIT
sleep 1
mkdir -p "$OUT/images"
node "$ROOT/marketing/kit/render-kit.mjs" "http://127.0.0.1:$PORT" "$OUT/images"
magick "$OUT/images/og-home.png" -strip -quality 86 "$MEDIA/og-home.jpg"
for format in "${FORMATS[@]}"; do
  node "$HERE/render.mjs" "http://127.0.0.1:$PORT" "$format" "$WORK/$format.mp4" 60
  # -14 LUFS is where YouTube, Instagram and TikTok level their sound.
  ffmpeg -v error -y -i "$WORK/$format.mp4" -i "$WORK/music.wav" -af "volume=-3dB" \
    -c:v libx264 -preset slow -crf 18 -maxrate 14M -bufsize 28M -pix_fmt yuv420p -c:a aac -b:a 256k -ar 48000 \
    -movflags +faststart "$OUT/scorebug-live-$format.mp4"
done

if [ -f "$WORK/wide.mp4" ]; then
  ffmpeg -v error -y -i "$WORK/wide.mp4" -i "$WORK/music.wav" -af "volume=-3dB" -vf scale=1280:720:flags=lanczos,fps=30 \
    -c:v libx264 -preset veryslow -crf 22 -pix_fmt yuv420p -c:a aac -b:a 128k -ar 48000 -movflags +faststart "$MEDIA/film.mp4"
  node "$HERE/render.mjs" "http://127.0.0.1:$PORT" wide --stills "$WORK" 3.5
  magick "$WORK/wide-3.5.jpg" -resize 1280x720 -strip -quality 84 "$MEDIA/film.jpg"
fi
ls -l "$OUT"
