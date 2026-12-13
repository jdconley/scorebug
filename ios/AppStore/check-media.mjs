// Standalone local check, also run before upload-media.mjs replaces any remote sets.
import { execFileSync } from 'node:child_process';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
const shots = process.argv[2] ?? join(here, 'screenshots');
const captions = JSON.parse(readFileSync(join(here, 'captions.json'), 'utf8'));
export const preview = join(here, 'preview', 'iphone-preview.mp4');

function checkImage(file, sizes) {
  const result = execFileSync('magick', ['identify', '-format', '%wx%h:%A', file], { encoding: 'utf8' });
  if (!sizes.some(size => [size + ':Undefined', size + ':False'].includes(result))) throw new Error(`${file}: unexpected size or alpha (${result})`);
}

function set(prefix, ext, sizes, count = captions.length) {
  const names = readdirSync(shots).filter(f => f.startsWith(prefix + '-') && f.endsWith(ext));
  if (count < 1 || count > 10 || names.length !== count) throw new Error(`Expected ${count} ${prefix} screenshots`);
  return Array.from({ length: count }, (_, i) => {
    const file = join(shots, prefix + '-' + (i + 1) + ext);
    checkImage(file, sizes);
    return file;
  });
}

export const iphone = set('iphone', '.jpg', ['1320x2868', '2868x1320']);
export const ipad = set('ipad', '.jpg', ['2064x2752', '2752x2064']);
export const watch = set('watch', '.png', ['422x514'], 3);
for (const assets of ['Assets', 'WatchAssets']) {
  checkImage(join(here, '../Resources', assets + '.xcassets/AppIcon.appiconset/AppIcon.png'), ['1024x1024']);
}
checkImage(join(here, 'creative/header.png'), ['3840x1646']);
checkImage(join(here, 'creative/search.png'), ['3840x2560']);
const { format, streams } = JSON.parse(execFileSync('ffprobe', [
  '-v', 'error', '-show_format', '-show_streams', '-of', 'json', preview,
]));
const video = streams.find(s => s.codec_type === 'video');
const audio = streams.find(s => s.codec_type === 'audio');
if (!(format.duration >= 15 && format.duration <= 30 && video?.width === 1920 && video.height === 886 &&
      video.codec_name === 'h264' && video.r_frame_rate === '30/1' && audio?.codec_name === 'aac' && audio.channels === 2))
  throw new Error('Expected 15–30 s of 1920x886 H.264 at 30 fps with stereo AAC');
console.log(`Checked icons, artwork, ${iphone.length + ipad.length + watch.length} screenshots and ${format.duration}s preview`);
