#!/bin/bash
# capture-watch.sh <watch-simulator-udid> <out-dir>
# Raw Apple Watch screenshots: builds the Watch app, then launches it with match states passed in
# SCOREBUG_WATCH_ENVELOPE (a Debug Simulator-only hook in WatchLink), so no paired iPhone is needed.
set -euo pipefail
W=$1; OUT=$2
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$OUT"
(cd "$ROOT/ios" && xcodegen generate -q)
xcodebuild build -project "$ROOT/ios/Scorebug.xcodeproj" -scheme ScorebugWatch \
  -destination "platform=watchOS Simulator,id=$W" -derivedDataPath "$ROOT/ios/DerivedData/Watch" \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- -quiet
xcrun simctl boot "$W" 2>/dev/null || true
xcrun simctl bootstatus "$W" -b >/dev/null
xcrun simctl install "$W" "$ROOT/ios/DerivedData/Watch/Build/Products/Debug-watchsimulator/ScorebugWatch.app"

team() {
  printf '"left":{"slot":"team1","shortName":"WILDCATS","color":"#2563eb","points":%s,"sets":%s},' "$1" "$2"
  printf '"right":{"slot":"team2","shortName":"MUSTANGS","color":"#dc2626","points":%s,"sets":%s}' "$3" "$4"
}
stream_live='"stream":{"state":"live","health":"good","rung":"1080p","backlogMs":120,"cameraName":"Bench iPhone","canWatchCamera":true}'
snap() {
  local name=$1 env_json=$2 screen=${3:-} frame=${4:-}
  SIMCTL_CHILD_SCOREBUG_WATCH_ENVELOPE="$env_json" \
    SIMCTL_CHILD_SCOREBUG_WATCH_DEMO_SCREEN="$screen" \
    SIMCTL_CHILD_SCOREBUG_WATCH_DEMO_FRAME="$frame" \
    xcrun simctl launch --terminate-running-process "$W" live.scorebug.app.watchkitapp >/dev/null
  sleep 3
  xcrun simctl io "$W" screenshot "$OUT/$name.png" >/dev/null 2>&1
  magick "$OUT/$name.png" -alpha off -strip "$OUT/$name.png"   # the App Store rejects alpha
}
base='"version":1,"matchId":"m","setsToWin":2,"canScore":true,"canUndo":true,"ended":false,"busy":false,"isLive":true,"streamHealth":"good","connection":"online","queuedCount":0'
snap score "{\"state\":{$base,$(team 18 1 15 0),\"set\":2,\"asksToSwap\":false},$stream_live,\"matches\":[],\"hasDay\":true,\"sentAt\":1}"
snap setpoint "{\"state\":{$base,$(team 25 1 23 0),\"set\":2,\"asksToSwap\":false,\"prompt\":{\"winner\":\"team1\",\"set\":2,\"winnerPoints\":25,\"loserPoints\":23,\"decidesMatch\":true,\"title\":\"Wildcats wins set 2?\",\"scoreLine\":\"25 – 23\",\"confirmLabel\":\"End match\"}},$stream_live,\"matches\":[],\"hasDay\":true,\"sentAt\":1}"
snap swap "{\"state\":{$base,$(team 0 1 0 1),\"set\":3,\"asksToSwap\":true},$stream_live,\"matches\":[],\"hasDay\":true,\"sentAt\":1}"
snap stream "{\"state\":{$base,$(team 18 1 15 0),\"set\":2,\"asksToSwap\":false},$stream_live,\"matches\":[],\"hasDay\":true,\"sentAt\":1}" stream 2
ls "$OUT"
