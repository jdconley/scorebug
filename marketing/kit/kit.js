// The still graphics for social profiles and launch posts, one per ?card=. render-kit.mjs shoots
// them all; sizes are each network's own.
import { Ball } from './ball.js';

const MARK = '<img src="assets/icon.png" alt="">SCOREBUG <b>LIVE</b>';
const FREE = 'Free on the App Store';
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
  'post-grandma-4x5': [
    1080,
    1350,
    text('GRANDMA’S<br><span class="or">800 MILES</span><br>AWAY.', 70, 70, 222) +
      text('SHE’S NOT<br>MISSING<br><span class="red">A POINT.</span>', 70, 700, 150) +
      `<div style="left:70px;top:1210px">${mark(64)}</div>`,
    [850, 880, 165, 2.1],
  ],
  'post-launch-1x1': [
    1080,
    1080,
    center('<span class="tag">NOW ON THE APP STORE</span>', 70, 52) +
      text('LIVE VOLLEYBALL.<br><span class="or">SCORE ON SCREEN.</span>', null, 186, 144, 't c') +
      phone(540, 705, 920) +
      center(mark(58), 972, 58),
  ],
  'story-launch-9x16': [
    1080,
    1920,
    center('<span class="tag">NOW ON THE APP STORE</span>', 290, 60) +
      text(
        'LIVE<br>VOLLEYBALL.<br><span class="or">SCORE ON<br>SCREEN.</span>',
        null,
        420,
        188,
        't c',
      ) +
      phone(540, 1375, 940) +
      center(mark(72), 1660, 72),
  ],
  'og-home': [
    1200,
    630,
    `<div style="left:64px;top:56px">${mark(50)}</div>` +
      text('LIVE VOLLEYBALL.<br><span class="or">SCORE ON SCREEN.</span>', 64, 160, 124) +
      text('One link. Every match. All season.', 66, 432, 32, 'sub') +
      text(FREE, 66, 490, 32, 'sub') +
      phone(925, 505, 520, 'rotateY(-22deg) rotateX(8deg) rotateZ(-4deg)'),
  ],
  'youtube-thumbnail': [
    1280,
    720,
    text('GRANDMA’S 800 MILES AWAY.', 56, 58, 92, 't or') +
      text('SHE’S NOT<br>MISSING<br><span class="red">A POINT.</span>', 56, 168, 180),
    [1010, 420, 190, 2.1],
  ],
  'x-header-1500x500': [
    1500,
    500,
    text('LIVE VOLLEYBALL.<br><span class="or">SCORE ON SCREEN.</span>', 440, 128, 110) +
      text(`${FREE} · scorebug.live`, 444, 352, 30, 'sub'),
    [1290, 250, 105, 2.1],
  ],
  'youtube-banner-2560x1440': [
    2560,
    1440,
    text('LIVE VOLLEYBALL.<br><span class="or">SCORE ON SCREEN.</span>', 530, 570, 140) +
      text(`${FREE} · scorebug.live`, 535, 850, 36, 'sub') +
      bug(1570, 600, 460),
    [2290, 720, 170, 2.1],
  ],
  'facebook-cover-1640x624': [
    1640,
    624,
    text('LIVE VOLLEYBALL.<br><span class="or">SCORE ON SCREEN.</span>', 250, 176, 116) +
      text(`${FREE} · scorebug.live`, 254, 414, 32, 'sub') +
      bug(1050, 200, 350),
  ],
  'linkedin-cover-2256x382': [
    2256,
    382,
    text('LIVE VOLLEYBALL. <span class="or">SCORE ON SCREEN.</span>', 560, 104, 100) +
      text(`${FREE} · scorebug.live`, 564, 226, 34, 'sub'),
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
