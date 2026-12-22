# Scorebug Live release kit

[App Store Connect](https://appstoreconnect.apple.com/apps/6835267544/distribution/ios/version/inflight) ·
US English · Sports / Photo & Video · Free · US storefront · Manual release

## Brand

Use **Scorebug Live** for the app name, store listing, wordmark and download links. Use
**Scorebug** as the short name in sentences. Use **scoreboard** for the graphic on the
stream. Keep the domain `scorebug.live`, bundle identifiers and `scorebug://` links unchanged.

The wordmark uses uppercase Barlow Condensed Bold, off-white `#F2F4F7` and live red
`#E5372C` on `#0B0D10`. The sample teams are Wildcats in blue `#2563EB` and Mustangs in
orange `#F97316`. Only the live video carries the scoreboard. The team watch link works
without YouTube. A connected channel also broadcasts publicly.

Run `swift ios/Resources/AppIcon/make-icon.swift` from the repo root to generate both
1024-pixel app icons, the Welcome icon, the web icons and favicon. Then regenerate the
share card with [og-team-card.py](../../scripts/og-team-card.py) using its setup instructions.

## Before review

- [ ] Merge the tested app and site changes through the normal release workflows. Confirm
      the updated [home](https://scorebug.live), [support](https://scorebug.live/support),
      [privacy](https://scorebug.live/privacy), [terms](https://scorebug.live/terms) and
      [account deletion](https://scorebug.live/account/delete) pages are live.
- [ ] Select a processed, signed TestFlight build from this revision. Check the icon, display
      name and version on both devices. Run the [field test](../../docs/field-test.md) and
      [review steps](review-notes.txt) on hardware. Verify App Attest, Photos, microphone,
      camera, Apple Watch scoring, links, sign-in, deletion and streaming without YouTube.
      Check Google OAuth verification and test a live-enabled channel with an external account.
- [ ] Verify the 13+ override, parental controls, age assurance and user-generated content
      declarations against the signed build and [Apple’s questionnaire](https://developer.apple.com/help/app-store-connect/manage-app-information/set-an-app-age-rating).
      Check the [Declared Age Range capability](https://developer.apple.com/documentation/DeclaredAgeRange)
      on the app ID, provisioning profile and signed archive. The TestFlight script checks
      the app’s signed entitlement before uploading. Exercise mandatory sharing, refusal
      and offline behavior on devices. Have counsel review regional requirements, policy text,
      youth sports permissions and the guardian declaration before release.
- [ ] Apply migration 0008 before deploying the Worker. Coordinate rollout with TestFlight.
      Previous clients lack enrollment and the scoring session header. Avoid switching mid-match.
      Test an existing unclassified account. If a legacy teen owns a team or has a connected channel,
      resolve that assignment with Support before enrollment. Never transfer ownership to a minor.
- [ ] Verify [content rights and moderation](https://developer.apple.com/app-store/review/guidelines/#user-generated-content).
      Assign staff to monitor /admin and support email during streams. Check viewer reports,
      stream termination, account suspension and restoration. Reports email the owner.
      Confirm the policy for responding to reports and handling appeals and age corrections.
- [ ] Review the published [App Privacy answers](https://developer.apple.com/app-store/app-privacy-details/)
      against [PrivacyInfo.xcprivacy](../Resources/PrivacyInfo.xcprivacy) and the privacy policy.
      The manifest declares no tracking. For app functionality it lists linked name, email,
      user ID, device ID, other user content, photos or videos, audio, performance data and Other Data Types (age band and consent records).
      Check the installation ID, latest camera health report, temporary Cloudflare playback
      recordings, optional YouTube broadcasts and embedded player. Clean recordings stay in Photos.
- [ ] Confirm review contact, free price, territories, export compliance and manual release.
      Verify all media has finished processing. Submission is a separate action.
- [ ] After public release, set `APP_STORE_URL` in `apps/control-plane/wrangler.jsonc` to
      `https://apps.apple.com/us/app/id6835267544` and verify the home, invite and join buttons.

## Draft copy

What to say, and in what order, comes from [marketing/message.md](../../marketing/message.md).

[listing.json](listing.json) and [review-notes.txt](review-notes.txt) are the source for the
English listing and review instructions. No demo login is needed. The scripts use the
App Store Connect key described in [the release guide](../README.md#release) and check
the draft against `MARKETING_VERSION` in `ios/Project.yml`.

```sh
node ios/AppStore/listing.mjs --copy-only --dry-run
node ios/AppStore/listing.mjs --copy-only
```

Without `--copy-only`, the script also configures categories, copyright, manual release,
price, initial availability and the review contact copied from `reviewContactFromApp`.
Neither mode sets privacy, content rights or age declarations.

## Rebuild the media

Use dedicated simulators. The script reinstalls the app, resets its local test data and
overrides the status bar. Install dependencies with `pnpm install --frozen-lockfile`.
Use Xcode, XcodeGen, SRT, FFmpeg, ImageMagick 7 and WebP. The local Worker and SRT
listener need ports 8787 and 9000. The fixture is a generated empty gym with no real people.
Run the captures one at a time from the repo root.

```sh
export SCOREBUG_STORE_CLIP="$(mktemp -d)/gym.mov"
ios/AppStore/capture.sh <iphone-17-pro-max-udid> /tmp/raw-iphone
ios/AppStore/capture.sh <ipad-pro-13-udid> /tmp/raw-ipad
ios/AppStore/capture-watch.sh <watch-ultra-3-udid> /tmp/raw-watch
swift ios/AppStore/frame.swift /tmp/raw-iphone ios/AppStore/screenshots iphone
swift ios/AppStore/frame.swift /tmp/raw-ipad ios/AppStore/screenshots ipad
n=1; for s in score setpoint swap; do cp /tmp/raw-watch/$s.png ios/AppStore/screenshots/watch-$n.png; n=$((n+1)); done
ios/AppStore/preview.sh <iphone-17-pro-max-udid> ios/AppStore/preview
ios/AppStore/creative.sh ios/AppStore/creative
scripts/build-site-media.sh /tmp/raw-watch ios/AppStore/preview/iphone-preview.mp4
node ios/AppStore/check-media.mjs
```

[StoreMediaTests](../AppUITests/StoreMediaTests.swift) drives the match and marks the preview
take. [captions.json](captions.json) controls screenshot order. The simulator uses a local
team and a sample watch link. Keep test QR codes and debug settings out of store media.

## Replace draft media

`node ios/AppStore/upload-media.mjs` validates the local files before replacing the draft's
[device sets](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/).
It keeps the matching prefix of each set on retries. The iPhone set uses 1320×2868
(`APP_IPHONE_67`), iPad uses 2064×2752, and Watch uses unframed 422×514 PNGs.
The [preview](https://developer.apple.com/help/app-store-connect/reference/app-information/app-preview-specifications/)
uses 1920×886 H.264 with stereo AAC. Check the video processing state separately.

Manage [Header and Search Results](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-your-app-store-assets)
separately in the draft or via Asset Library placements. Use `creative/header.png`
(3840×1646) and `creative/search.png` (3840×2560). Remove superseded custom display sets
only after their replacements have processed.
