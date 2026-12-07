# Vendored for the team page

`hls.light.min.js` is [hls.js](https://github.com/video-dev/hls.js) **1.6.19**, `dist/hls.light.min.js`
from the npm package (`npm pack hls.js@1.6.19`), licensed Apache-2.0 (`hls.js.LICENSE`, the
package's `LICENSE`). public/team.js loads it only in browsers that can't play HLS natively.

Two edits to the npm file: a `/*! … */` license banner on the first line (the minified file has
none), and its last line, `//# sourceMappingURL=hls.light.min.js.map`, removed (the map isn't
vendored). The npm file's SHA-256 is
`997b01f5943bbc5750c4f52c5e6671d161728104b03c75ec4ea4eb7db9628ab6`.

To update: `npm pack hls.js@<version>` into a scratch directory, repeat the two edits, and update
the version here and in the banner.
