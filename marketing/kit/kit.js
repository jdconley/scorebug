// The still graphics for social profiles and launch posts, one per ?card=. render-kit.mjs shoots
// them all; sizes are each network's own.
import { Ball } from './ball.js';

const MARK = '<img src="assets/icon.png" alt="">SCOREBUG <b>LIVE</b>';
const FREE = 'Free on the App Store';
const LINE = 'One stream all day. It stays on when the signal doesn’t.';
const status = (label, color, size, x, y) =>
  `<div class="health" style="font-size:${size}px;left:${x}px;top:${y}px"><b>LIVE</b>7:34:41<i style="background:${color}"></i>${label}</div>`;
const text = (html, x, y, size, cls = 't') =>
  `<div class="${cls}" style="font-size:${size}px;top:${y}px;${x === null ? '' : `left:${x}px`}">${html}</div>`;
const phone = (cx, cy, w, turn = 'rotateY(-14deg) rotateX(7deg) rotateZ(-3deg)') => {
  const h = (w * 886) / 1920;
  return `<div class="device phone" style="--k:${w / 1920}px;width:${w}px;height:${h}px;left:${cx - w / 2}px;top:${cy - h / 2}px;border-radius:${w * 0.057}px;transform:perspective(${w * 2}px) ${turn}"><img src="assets/app/080.jpg" alt=""></div>`;
};
const center = (inner, y, size) =>
  `<div class="c" style="top:${y}px;font-size:${size}px"><span style="display:inline-flex">${inner}</span></div>`;
const mark = (size) => `<span class="mark" style="font-size:${size}px">${MARK}</span>`;
const bug = (x, y, w) =>
  `<img src="assets/bug.png" alt="" style="left:${x}px;top:${y}px;width:${w}px;filter:drop-shadow(0 ${w / 40}px ${w / 18}px rgba(0,0,0,.5))">`;

/** name: [width, height, html, ball?: [x, y, radius, angle], gym?] */
const CARDS = {
  avatar: [
    1080,
    1080,
    '<img src="assets/icon.png" alt="" style="left:190px;top:190px;width:700px;border-radius:157px;box-shadow:0 40px 90px rgba(0,0,0,.6)">',
  ],
  'post-signal-4x5': [
    1080,
    1350,
    text('THE GYM’S<br>SIGNAL<br>DROPS.', 70, 70, 222) +
      text('YOUR STREAM<br><span class="or">STAYS ON.</span>', 70, 740, 178) +
      status('No signal', '#ff453a', 42, 70, 1100) +
      `<div style="left:70px;top:1220px">${mark(64)}</div>`,
    [850, 560, 165, 2.1],
  ],
  'post-corner-1x1': [
    1080,
    1080,
    text('MIC’S OFF. <span class="or">SHOW’S ON.</span>', null, 76, 122, 't c') +
      '<img src="assets/break/072.jpg" alt="" style="left:40px;top:222px;width:1000px;border-radius:28px;box-shadow:0 0 0 3px #2a3038,0 40px 90px rgba(0,0,0,.6)">' +
      text(
        'What families see between matches.<br>Yes, it can hit the corner.',
        null,
        820,
        40,
        'sub c',
      ) +
      center(mark(58), 962, 58),
  ],
  'post-launch-1x1': [
    1080,
    1080,
    center('<span class="tag">NOW ON THE APP STORE</span>', 70, 52) +
      text('BUILT FOR<br><span class="or">TOURNAMENT DAY.</span>', null, 186, 144, 't c') +
      phone(540, 705, 920) +
      center(mark(58), 972, 58),
  ],
  'story-launch-9x16': [
    1080,
    1920,
    center('<span class="tag">NOW ON THE APP STORE</span>', 290, 60) +
      text('BUILT FOR<br>TOURNAMENT<br><span class="or">DAY.</span>', null, 420, 188, 't c') +
      phone(540, 1375, 940) +
      center(mark(72), 1660, 72),
  ],
  'og-home': [
    1200,
    630,
    `<div style="left:64px;top:56px">${mark(50)}</div>` +
      text('BUILT FOR<br><span class="or">TOURNAMENT DAY.</span>', 64, 160, 124) +
      text('One stream all day. It stays on<br>when the signal doesn’t.', 66, 418, 32, 'sub') +
      text(FREE, 66, 526, 32, 'sub') +
      phone(925, 505, 520, 'rotateY(-22deg) rotateX(8deg) rotateZ(-4deg)'),
  ],
  'youtube-thumbnail': [
    1280,
    720,
    text('THREE MATCHES.<br>BAD SIGNAL.<br><span class="or">ONE STREAM.</span>', 56, 92, 184),
    [1090, 520, 140, 2.1],
  ],
  'x-header-1500x500': [
    1500,
    500,
    text('BUILT FOR<br><span class="or">TOURNAMENT DAY.</span>', 440, 128, 110) +
      text(LINE, 444, 352, 30, 'sub'),
    [1290, 250, 105, 2.1],
  ],
  'youtube-banner-2560x1440': [
    2560,
    1440,
    text('BUILT FOR<br><span class="or">TOURNAMENT DAY.</span>', 530, 570, 140) +
      text(LINE, 535, 850, 36, 'sub') +
      bug(1570, 600, 460),
    [2290, 720, 170, 2.1],
  ],
  'facebook-cover-1640x624': [
    1640,
    624,
    text('BUILT FOR<br><span class="or">TOURNAMENT DAY.</span>', 250, 176, 116) +
      text(LINE, 254, 414, 32, 'sub') +
      bug(1050, 200, 350),
  ],
  'linkedin-cover-2256x382': [
    2256,
    382,
    text('BUILT FOR <span class="or">TOURNAMENT DAY.</span>', 560, 104, 100) +
      text(LINE, 564, 226, 34, 'sub'),
    [2090, 191, 110, 2.1],
  ],
};

const name = new URLSearchParams(location.search).get('card');
const [W, H, html, ball] = CARDS[name];
const stage = document.querySelector('#stage');
const u = Math.min(W, H) / 1080;
stage.style.cssText = `width:${W}px;height:${H}px;--u:${u}px`;
const line = (a, b, c, d) =>
  `<line x1="${a * W}" y1="${b * H}" x2="${c * W}" y2="${d * H}" stroke-width="${Math.max(2, 4 * u)}"/>`;
stage.innerHTML =
  `<div id="ground"><i class="glow blue"></i><i class="glow orange"></i><svg id="lines">${line(-0.1, 1.1, 0.42, -0.1)}${line(1.1, 1.1, 0.58, -0.1)}</svg></div>` +
  html +
  (ball ? '<canvas id="ball"></canvas>' : '');
if (ball) {
  const [x, y, r, angle] = ball;
  new Ball(document.querySelector('#ball'), W, H).draw([x, y, r], [x, y, r], angle);
}
window.ready = Promise.all([
  document.fonts.load('700 20px "Barlow Condensed"'),
  ...[...document.images].map((i) => i.decode()),
]);
