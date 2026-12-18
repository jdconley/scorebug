// The sizzle film as a pure function of time: seek(t) draws the frame at t seconds. render.mjs
// steps it frame by frame; open film.html?play in a browser to watch it, or ?t=12.5 for one frame.
// The cut sits on a 120 BPM grid (a beat every 0.5 s) shared with music.py.
import { Ball } from './ball.js';

const q = new URLSearchParams(location.search);
const FORMATS = { wide: [1920, 1080], tall: [1080, 1920], feed: [1080, 1350] };
const format = q.get('format') ?? 'wide';
const [W, H] = FORMATS[format];
const wide = format === 'wide';
const tall = format === 'tall';
const u = W / (wide ? 1920 : 1080);
export const DURATION = 33;

const $ = (s) => document.querySelector(s);
const stage = $('#stage');
stage.style.cssText = `width:${W}px;height:${H}px;--u:${u}px`;
const pick = (a, b, c) => (wide ? a : tall ? b : c);

// --- easing -------------------------------------------------------------------------------------
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const mix = (a, b, p) => a + (b - a) * p;
const at = (t, a, b) => clamp((t - a) / (b - a));
const out = (p) => 1 - (1 - p) ** 4;
const expo = (p) => (p >= 1 ? 1 : 1 - 2 ** (-10 * p));
const inOut = (p) => (p < 0.5 ? 4 * p ** 3 : 1 - (-2 * p + 2) ** 3 / 2);
const back = (p) => 1 + 2.2 * (p - 1) ** 3 + 1.2 * (p - 1) ** 2;
/** A hit at time h: 1 on the beat, gone by h + d. */
const hit = (t, h, d = 0.4) => (t < h ? 0 : (1 - clamp((t - h) / d)) ** 3);
const shake = (t, h, size) => {
  const k = hit(t, h, 0.45) * size;
  return [Math.sin(t * 91) * k, Math.cos(t * 77) * k];
};
const show = (el, on) => (el.style.visibility = on ? 'visible' : 'hidden');

// --- type ---------------------------------------------------------------------------------------
// [in, out, lines: [text, in, class?], {x, y, size, center, shadow}]
const L = pick(110, 70, 70);
const blocks = [
  [
    0,
    2,
    [
      ['GRANDMA’S', -0.1],
      ['800 MILES', 0.5, 'or'],
      ['AWAY.', 1],
    ],
    { x: L, y: pick(70, 470, 210), size: pick(330, 244, 244) },
  ],
  [
    2,
    4,
    [
      ['SHE’S NOT', 2],
      ['MISSING', 2.5],
      ['A POINT.', 3, 'red'],
    ],
    { x: L, y: pick(70, 470, 210), size: pick(330, 244, 244) },
  ],
  [
    4.4,
    8,
    [
      ['LIVE VOLLEYBALL.', 4.5],
      ['SCORE ON THE VIDEO.', 6],
    ],
    { x: L, y: pick(770, 1200, 1010), size: pick(142, 124, 124), shadow: 1 },
  ],
  ...(wide
    ? [
        [8.3, 10, [['FILM ON YOUR iPhone', 8.5]], { y: 64, size: 200, center: 1 }],
        [10, 11.85, [['EVERY MATCH SAVED TO PHOTOS', 10]], { y: 84, size: 148, center: 1 }],
      ]
    : [
        [
          8.3,
          10,
          [
            ['FILM ON', 8.5],
            ['YOUR iPhone', 8.75, 'or'],
          ],
          { x: L, y: tall ? 390 : 80, size: 208 },
        ],
        [
          10,
          11.85,
          [
            ['EVERY MATCH', 10],
            ['SAVED TO PHOTOS', 10.25, 'or'],
          ],
          { x: L, y: tall ? 440 : 120, size: 148 },
        ],
      ]),
  [
    12.3,
    16,
    [['TAP TO SCORE', 12.5]],
    { y: pick(60, 874, 598), size: pick(120, 120, 104), center: 1, pill: 1 },
  ],
  [
    16.3,
    18,
    [
      ['OR FROM', 16.5],
      ['YOUR WRIST', 16.75, 'or'],
    ],
    { x: L, y: pick(350, 300, 60), size: pick(212, 220, 170), center: !wide },
  ],
  [18, 22, [['ONE LINK.', 18]], { x: L, y: pick(70, 250, 50), size: pick(200, 212, 190) }],
  [
    18,
    22,
    [['ALL SEASON.', 19, 'or']],
    wide ? { x: 862, y: 70, size: 200 } : { x: L, y: tall ? 445 : 225, size: tall ? 212 : 190 },
  ],
  [
    22,
    24,
    [
      ['PICK YOUR', 22],
      ['SCOREBOARD', 22, 'or'],
    ].slice(0, wide ? 0 : 2),
    { y: pick(0, 1130, 900), size: 190, center: 1, shadow: 1 },
  ],
  [22, 24, wide ? [['PICK YOUR SCOREBOARD', 22]] : [], { y: 800, size: 180, center: 1, shadow: 1 }],
  [
    24,
    25.98,
    [
      ['SET', 24],
      ['POINT', 24.5, 'red'],
    ],
    { y: pick(230, 590, 320), size: pick(340, 370, 320), center: 1, shadow: 1 },
  ],
].map(([a, b, lines, o]) => {
  const el = document.createElement('div');
  el.className = `block${o.center ? ' center' : ''}${o.shadow ? ' shadow' : ''}${o.pill ? ' pill' : ''}`;
  el.style.cssText = `font-size:${o.size * u}px;top:${o.y * u}px;${o.center ? 'left:0;right:0' : `left:${o.x * u}px`}`;
  const spans = lines.map(([text, start, cls]) => {
    const line = el.appendChild(document.createElement('span'));
    line.className = 'line';
    const span = line.appendChild(document.createElement('span'));
    span.textContent = text;
    if (cls) span.className = cls;
    return [span, start];
  });
  $('#type').append(el);
  return { a, b, el, spans };
});

function type(t) {
  for (const { a, b, el, spans } of blocks) {
    const on = t >= a && t < b;
    show(el, on);
    if (!on) continue;
    el.style.transform = `scale(${1 + (t - a) * 0.008})`;
    if (el.classList.contains('pill')) el.style.opacity = at(t, spans[0][1], spans[0][1] + 0.08);
    for (const [span, start] of spans) {
      const p = expo(at(t, start, start + 0.32));
      span.style.transform = `translateY(${(1 - p) * 108}%) skewX(${(1 - p) * -14}deg)`;
    }
  }
}

// --- the gym: what viewers see ------------------------------------------------------------------
const cover = Math.max(W / 1672, H / 941);
let gym = { s: cover, x: 0, y: 0 };
/** Point the camera at image point (fx, fy) with zoom z, never past the photo's edge. */
function camera(z, fx, fy, [sx, sy] = [0, 0]) {
  const s = cover * z;
  gym = {
    s,
    x: clamp(W / 2 - fx * s + sx, W - 1672 * s, 0),
    y: clamp(H / 2 - fy * s + sy, H - 941 * s, 0),
  };
  $('#gym').style.transform = `translate(${gym.x}px,${gym.y}px) scale(${s})`;
}
const inGym = ([x, y, r]) => [x * gym.s + gym.x, y * gym.s + gym.y, r * gym.s];

// The transparent 4K overlays, cropped to the scoreboard: [left, top, width, height] in 3840x2160.
const BAR = [64, 60, 1040, 476];
const STYLES = { bar: BAR, setCard: [2480, 60, 1296, 492], lowerThird: [634, 1720, 2572, 304] };
const bugs = {};
/** Place a scoreboard where the stream draws it (wide), or at the top in full width (tall). */
function placeBug(el, src, box, pop) {
  if (el.dataset.src !== src) {
    el.src = bugs[src].src;
    el.dataset.src = src;
  }
  const [x, y, w, h] = box;
  const k = wide ? 0.5 : (box === STYLES.lowerThird ? 940 : 620) / w;
  const left = wide ? x * k : box === BAR ? 60 : (W - w * k) / 2;
  const top = wide ? y * k : tall ? 270 : 60;
  el.style.cssText += `;width:${w * k}px;height:${h * k}px;left:${left}px;top:${top}px;transform:scale(${1 + pop * 0.1})`;
  el.style.transformOrigin = 'center';
}

const arc = (p, a, b, lift) => [
  mix(a[0], b[0], p),
  mix(a[1], b[1], p) - 4 * lift * p * (1 - p),
  mix(a[2], b[2], p),
];
/** The rally: pass at 4, set at 5, spike at 5.5, down at 5.7. In gym photo pixels. */
function rally(t) {
  if (t < 5) return arc(at(t, 4, 5), [1180, 760, 190], [800, 330, 56], 170);
  if (t < 5.5) return arc(at(t, 5, 5.5), [800, 330, 56], [560, 190, 46], 120);
  if (t < 5.7) return arc(at(t, 5.5, 5.7), [560, 190, 46], [330, 548, 27], 0);
  return arc(at(t, 5.7, 6.4), [330, 548, 27], [-40, 500, 24], 130);
}

// --- devices ------------------------------------------------------------------------------------
const appFrames = [];
const APP_FROM = 51; // the first extracted frame of the app recording (30 fps)
const app = $('#app').getContext('2d');
function phone(t) {
  // The recording's points land at 2.8 s and 4.9 s; play it so they land on 9 and 11.
  const source = 2.8 + (t - 9) * 1.05;
  const frame = clamp(Math.round(source * 30) - APP_FROM, 0, appFrames.length - 1);
  app.drawImage(appFrames[frame], 0, 0);
  const k = pick(0.74, 0.52, 0.52) * u;
  const el = $('#phone');
  el.style.setProperty('--k', `${k}px`);
  // Starts as the whole picture, then pulls back into the phone.
  const p = inOut(at(t, 8, 8.75));
  const fill = Math.max(W / (1920 * k), H / (886 * k)) * 1.04;
  const cx = mix(W / 2, pick(960, 540, 540) * u, p);
  const cy = mix(H / 2, pick(670, 1120, 830) * u, p);
  const drift = at(t, 8.75, 12);
  el.style.left = `${cx - 960 * k}px`;
  el.style.top = `${cy - 443 * k}px`;
  el.style.transform = `scale(${mix(fill, 1 + drift * 0.04, p)}) rotateY(${p * mix(-22, 10, drift)}deg) rotateX(${p * mix(11, 6, drift)}deg) rotateZ(${p * mix(-3, 1, drift)}deg)`;
  // A thumb on the side that scored.
  const [h, x] = t < 10 ? [9, 0.83] : [11, 0.2];
  const s = at(t, h - 0.06, h + 0.45);
  const tap = $('#tap');
  const d = 150 * k * (0.5 + expo(s));
  tap.style.cssText = `width:${d}px;height:${d}px;left:${x * 1920 * k - d / 2}px;top:${0.62 * 886 * k - d / 2}px;opacity:${s > 0 ? 1 - s : 0}`;
}

const taps = [
  [13, 'away', 21],
  [14, 'home', 24],
  [15, 'away', 22],
];
function split(t) {
  const slam = expo(at(t, 11.78, 12.08));
  const [a, b] = document.querySelectorAll('.half');
  const gap = 0;
  const boxes = wide
    ? [
        [0, 0, W / 2 - gap, H],
        [W / 2 + gap, 0, W / 2 - gap, H],
      ]
    : [
        [0, 0, W, H / 2],
        [0, H / 2, W, H / 2],
      ];
  const size = pick(620, 620, 480) * u;
  for (const [i, el] of [a, b].entries()) {
    const [x, y, w, h] = boxes[i];
    const off = (1 - slam) * (i ? 1 : -1) * 102;
    const punch = Math.max(
      ...taps.map(([at, side]) => ((side === 'away') === !!i ? hit(t, at, 0.35) : 0)),
    );
    el.style.cssText = `left:${x}px;top:${y}px;width:${w}px;height:${h}px;transform:translate${wide ? 'Y' : 'X'}(${off}%);filter:brightness(${1 + punch * 0.35});padding-${wide ? 'top' : i ? 'top' : 'bottom'}:${pick(90, 60, 50) * u}px`;
    const em = el.querySelector('em');
    em.style.fontSize = `${size}px`;
    em.style.transform = `scale(${1 + punch * 0.16})`;
  }
  let score = { home: 23, away: 20 };
  for (const [when, side, value] of taps) if (t >= when) score = { ...score, [side]: value };
  $('#home').textContent = score.home;
  $('#away').textContent = score.away;
  const last = taps.findLast(([when]) => t >= when - 0.05);
  const r = $('#ripple');
  show(r, !!last);
  if (!last) return;
  const s = at(t, last[0] - 0.05, last[0] + 0.5);
  const [x, y, w, h] = boxes[last[1] === 'away' ? 1 : 0];
  const d = (120 + 330 * expo(s)) * u;
  r.style.cssText += `;width:${d}px;height:${d}px;left:${x + w * 0.78 - d / 2}px;top:${y + h * pick(0.74, 0.52, 0.52) - d / 2}px;opacity:${(1 - s) * 0.9}`;
}

function watch(t) {
  const el = $('#watch');
  const k = pick(1.34, 1.3, 1.02) * u;
  el.style.setProperty('--k', `${k}px`);
  const p = inOut(at(t, 16, 16.6));
  const drift = at(t, 16.6, 18);
  const x = mix(0, pick(480, 0, 0) * u, p);
  const y = mix(0, pick(0, 240, 175) * u, p);
  el.style.transform = `translate(-50%,-50%) translate(${x}px,${y}px) scale(${mix(pick(3.4, 2.6, 2.6), 1 + drift * 0.05, p)}) rotateY(${p * mix(-26, -14, drift)}deg) rotateZ(${p * mix(9, 6, drift)}deg)`;
}

// --- one link -----------------------------------------------------------------------------------
const WATCHERS = [
  ['GRANDMA’S COUCH', 'tablet', 20, pick([110, 560, 540], [70, 850, 540], [70, 580, 480])],
  ['DAD’S WORK TRIP', 'laptop', 20.5, pick([735, 590, 560], [565, 1110, 440], [565, 770, 430])],
  ['THE OTHER GYM', 'handset', 21, pick([1385, 640, 440], [80, 1350, 440], [80, 1035, 350])],
].map(([label, kind, start, [x, y, w]]) => {
  const el = document.createElement('div');
  const h = kind === 'tablet' ? w * 0.66 : w * 0.5625;
  el.className = `watcher ${kind}`;
  el.style.cssText = `left:${x * u}px;top:${y * u}px;width:${w * u}px;--sh:${h * u}px;--label:${pick(52, 46, 42)}`;
  el.innerHTML = `<div class="screen" style="height:${h * u}px;border-radius:${{ tablet: 26, laptop: 14, handset: 36 }[kind] * u}px"><img src="assets/gym.jpg" style="object-fit:cover"><img src="assets/bar-24-22.png" style="height:auto;width:100%"></div><p>${label}</p>`;
  $('#devices').append(el);
  return { el, start };
});
const URL_TEXT = 'scorebug.live/wildcats';
function link(t) {
  const pill = $('#pill');
  const size = pick(74, 70, 66) * u;
  const typed = Math.floor(at(t, 18.4, 19.3) * URL_TEXT.length);
  $('#url').textContent = URL_TEXT.slice(0, typed);
  pill.querySelector('u').style.opacity = Math.floor(t * 4) % 2 ? 0.2 : 1;
  const p = back(at(t, 18.2, 18.5));
  pill.style.cssText = `font-size:${size}px;left:${L * u}px;top:${pick(320, 685, 435) * u}px;transform-origin:0 50%;transform:scale(${Math.max(0.001, p)});opacity:${at(t, 18.2, 18.28)}`;
  for (const { el, start } of WATCHERS) {
    const p = at(t, start - 0.05, start + 0.35);
    show(el, p > 0);
    el.style.transform = `translateY(${(1 - expo(p)) * 260 * u}px) scale(${mix(0.8, 1, back(p)) + (t - start) * 0.01})`;
    el.style.opacity = at(p, 0, 0.3);
  }
}

// --- the win ------------------------------------------------------------------------------------
const flakes = Array.from({ length: 230 }, (_, i) => {
  const r = (n) => (((Math.sin(i * 127.1 + n * 311.7) * 43758.5453) % 1) + 1) % 1;
  return {
    a: r(1) * Math.PI * 2,
    v: 500 + r(2) * 1500,
    s: 9 + r(3) * 18,
    w: r(4) * 12,
    c: i % 4,
    d: r(5),
  };
});
const confetti = $('#confetti').getContext('2d');
function party(t) {
  confetti.clearRect(0, 0, W, H);
  const s = t - 26;
  if (s < 0 || t > 29.1) return;
  for (const f of flakes) {
    const drag = (1 - Math.exp(-2.2 * s)) / 2.2;
    const x = W / 2 + Math.cos(f.a) * f.v * drag * (W / 1300) + Math.sin(s * 3 + f.w) * 24 * u;
    const y =
      H * 0.42 +
      Math.sin(f.a) * f.v * drag * (H / 1300) -
      260 * drag * u +
      210 * s * s * u * (0.6 + f.d);
    confetti.save();
    confetti.translate(x, y);
    confetti.rotate(s * (f.w - 6));
    confetti.scale(1, Math.cos(s * 7 + f.w));
    confetti.fillStyle = ['#fff', '#8fb4ff', '#f97316', '#0b1f52'][f.c];
    confetti.fillRect((-f.s * u) / 2, -f.s * u * 0.3, f.s * u, f.s * u * 0.6);
    confetti.restore();
  }
}
function win(t) {
  const el = $('#winbug');
  el.src ||= bugs['bar-25-22'].src;
  const [, , w, h] = BAR;
  const k = (pick(mix(1280, 980, inOut(at(t, 26.75, 27.15))), 940, 900) * u) / w;
  const up = inOut(at(t, 26.75, 27.15));
  const [sx, sy] = shake(t, 26, 34 * u);
  el.style.cssText = `width:${w * k}px;height:${h * k}px;left:${(W - w * k) / 2}px;top:${mix(H / 2 - (h * k) / 2, pick(90, 430, 180) * u, up)}px;transform:translate(${sx}px,${sy}px) scale(${mix(1.5, 1, expo(at(t, 26, 26.4)))})`;
  const chat = $('#chat');
  show(chat, t >= 26.95);
  chat.style.cssText += `;font-size:${pick(66, 64, 60) * u}px;left:${pick(470, 90, 90) * u}px;top:${pick(620, 960, 690) * u}px`;
  const [first, second] = chat.querySelectorAll('p');
  for (const [el, start] of [
    [first, 27],
    [second, 27.75],
  ])
    el.style.transform = `scale(${Math.max(0.001, back(at(t, start, start + 0.25)))})`;
  chat.querySelector('small').style.opacity = at(t, 27, 27.15);
}

function end(t) {
  const pop = (a, d = 0.35) => Math.max(0.001, back(at(t, a, a + d)));
  const rise = (a) =>
    `opacity:${at(t, a, a + 0.2)};transform:translateY(${(1 - expo(at(t, a, a + 0.4))) * 60 * u}px)`;
  const d = pick(270, 330, 290) * u;
  $('#icon').style.cssText = `width:${d}px;height:${d}px;transform:scale(${pop(29)})`;
  $('#mark').style.cssText =
    `font-size:${pick(220, 162, 162) * u}px;margin-top:${pick(44, 60, 44) * u}px;${rise(29.5)}`;
  $('#offer').style.cssText =
    `font-size:${pick(84, 78, 78) * u}px;margin-top:${pick(10, 16, 10) * u}px;${rise(30)}`;
  $('#cta').style.cssText =
    `font-size:${pick(42, 42, 40) * u}px;gap:${42 * u}px;margin-top:${pick(56, 80, 56) * u}px;${rise(30.5)}`;
}

// --- the ball -----------------------------------------------------------------------------------
const ball = new Ball($('#ball'), W, H);
/** Where the ball is at t, [x, y, radius] in stage pixels, or null when it's out of the shot. */
function ballAt(t) {
  const r0 = pick(150, 125, 125) * u;
  // Tossed up beside the opening lines, then hit straight at the camera.
  const tossX = pick(1480, 925, 925) * u;
  const tossY = pick(380, 1075, 815) * u;
  if (t >= 2.95 && t < 3.7) {
    const p = at(t, 2.95, 3.7);
    return [tossX, mix(H + r0, tossY, out(p)), r0];
  }
  if (t >= 3.7 && t < 4) {
    const p = at(t, 3.7, 4) ** 2.6;
    return [mix(tossX, W / 2, p), mix(tossY, H / 2, p), mix(r0, Math.hypot(W, H) * 0.62, p)];
  }
  if (t >= 4 && t < 6.4) return inGym(rally(t));
  // Set point: it hangs, then comes down on the camera.
  const hangY = pick(560, 1010, 735) * u;
  if (t >= 24 && t < 25.7) {
    const p = at(t, 24, 25.7);
    return [
      pick(1610, 540, 540) * u,
      hangY - Math.sin(p * Math.PI) * 60 * u + pick(0, 490, 420) * u,
      pick(190, 180, 150) * u,
    ];
  }
  if (t >= 25.7 && t < 26) {
    const p = at(t, 25.7, 26) ** 2.6;
    return [
      mix(pick(1610, 540, 540) * u, W / 2, p),
      mix(hangY + pick(0, 490, 420) * u, H / 2, p),
      mix(pick(190, 190, 160) * u, Math.hypot(W, H) * 0.62, p),
    ];
  }
  return null;
}

// --- the film -----------------------------------------------------------------------------------
const lines = [
  [-0.1, 1.1, 0.42, -0.1],
  [1.1, 1.1, 0.58, -0.1],
  [-0.1, 0.68, 1.1, 0.68],
];
$('#lines').innerHTML = lines
  .map(
    ([a, b, c, d]) =>
      `<line x1="${a * W}" y1="${b * H}" x2="${c * W}" y2="${d * H}" stroke-width="${4 * u}"/>`,
  )
  .join('');

export function seek(t) {
  const gymOn = (t >= 4 && t < 8) || (t >= 22 && t < 26);
  show($('#s-gym'), gymOn);
  show($('#s-phone'), t >= 8 && t < 12.1);
  show($('#tap'), t >= 8 && t < 12.1);
  show($('#s-split'), t >= 11.78 && t < 16);
  show($('#s-watch'), t >= 16 && t < 18);
  show($('#s-link'), t >= 18 && t < 22);
  show($('#s-win'), t >= 26 && t < 29);
  show($('#s-end'), t >= 29);
  if (!(t >= 18 && t < 22)) for (const { el } of WATCHERS) show(el, false);
  if (!(t >= 11.78 && t < 16)) show($('#ripple'), false);
  if (!(t >= 26 && t < 29)) show($('#chat'), false);
  $('#ground').style.background = t >= 26 && t < 29 ? '#1d4ed8' : '#0b0d10';
  show($('#lines'), !(t >= 26 && t < 29));
  const [g1, g2] = document.querySelectorAll('.glow');
  g1.style.transform = `translate(${Math.sin(t * 0.5) * 60 * u}px,${Math.cos(t * 0.4) * 50 * u}px)`;
  g2.style.transform = `translate(${Math.cos(t * 0.45) * 60 * u}px,${Math.sin(t * 0.6) * 50 * u}px)`;

  const bug = $('#bug');
  const style = $('#style');
  const live = $('#live');
  if (gymOn) {
    const first = t < 8;
    const styles = t >= 22 && t < 24;
    show(live, first);
    show(bug, !styles);
    show(style, styles);
    if (first) {
      camera(
        mix(1.16, 1.02, out(at(t, 4, 8))),
        pick(836, 640, 640),
        470,
        shake(t, 4, 30 * u).map((v, i) => v + shake(t, 5.7, 14 * u)[i]),
      );
      placeBug(bug, t < 6 ? 'bar-21-19' : 'bar-22-19', BAR, hit(t, 6, 0.5));
      live.style.cssText += `;font-size:${pick(46, 48, 44) * u}px;right:${60 * u}px;top:${pick(60, 290, 80) * u}px`;
      live.querySelector('i').style.opacity = 0.45 + 0.55 * Math.abs(Math.cos(t * Math.PI));
    } else if (styles) {
      const [name, fx, z] =
        t < 22.5
          ? ['bar', 500, 1.35]
          : t < 23
            ? ['setCard', 1150, 1.35]
            : ['lowerThird', 836, 1.12];
      const start = t < 22.5 ? 22 : t < 23 ? 22.5 : 23;
      camera(z + (t - start) * 0.06, fx, 430);
      placeBug(style, `style-${name}`, STYLES[name], hit(t, start, 0.3) * 1.4);
      // In the wide cut the lower third sits where the stream draws it, clear of the title.
      if (wide && name === 'lowerThird') style.style.top = `${600 * u}px`;
      if (!wide) style.style.top = `${(tall ? 780 : 560) * u}px`;
    } else {
      camera(1.2 + (t - 24) * 0.05, pick(560, 560, 560), 330);
      placeBug(bug, 'bar-24-22', BAR, Math.max(hit(t, 24, 0.3), hit(t, 25, 0.3)));
    }
    $('#gym').style.filter = t >= 24 ? 'brightness(0.34) saturate(0.7)' : '';
    $('#gym-shade').style.background =
      t >= 24
        ? 'radial-gradient(closest-side, transparent, rgba(5,7,12,.75))'
        : `linear-gradient(transparent ${pick(52, 52, 52)}%, rgba(5,7,12,${t >= 22 ? 0.7 : 0.86 * at(t, 4.3, 4.8)}))`;
  } else {
    show(live, false);
    show(bug, false);
    show(style, false);
  }
  if (t >= 8 && t < 12.1) phone(t);
  if (t >= 11.78 && t < 16) split(t);
  if (t >= 16 && t < 18) watch(t);
  if (t >= 18 && t < 22) link(t);
  if (t >= 26 && t < 29) win(t);
  if (t >= 29) end(t);
  party(t);
  type(t);

  const pos = ballAt(t);
  const prev = ballAt(t - 1 / 60) ?? pos;
  const jump = pos && Math.abs(pos[2] - prev[2]) > pos[2] * 0.5;
  const speed = t >= 24 && t < 25.7 ? 1.6 : 5;
  ball.draw(pos, jump ? pos : prev, t * speed);

  const flash = Math.max(
    hit(t, 4, 0.3),
    hit(t, 26, 0.35),
    hit(t, 29, 0.3) * 0.8,
    t >= 22 && t < 23.4 ? hit((t - 22) % 0.5, 0, 0.12) * 0.35 : 0,
  );
  $('#flash').style.opacity = flash;
  show($('#flash'), flash > 0.002);
}

// --- load ---------------------------------------------------------------------------------------
const load = async (src) => {
  const img = new Image();
  img.src = src;
  await img.decode();
  return img;
};
async function crop(name, box) {
  const img = await load(`assets/${name}.png`);
  const c = document.createElement('canvas');
  [c.width, c.height] = [box[2], box[3]];
  c.getContext('2d').drawImage(img, -box[0], -box[1]);
  bugs[name] = await load(c.toDataURL());
}
export const ready = Promise.all([
  document.fonts.load('700 20px "Barlow Condensed"'),
  ...['bar-21-19', 'bar-22-19', 'bar-24-22', 'bar-25-22'].map((n) => crop(n, BAR)),
  ...Object.entries(STYLES).map(([n, box]) => crop(`style-${n}`, box)),
  ...Array.from({ length: 130 }, async (_, i) => {
    appFrames[i] = await load(`assets/app/${String(i + 1).padStart(3, '0')}.jpg`);
  }),
  ...[...document.images].filter((i) => i.getAttribute('src')).map((i) => i.decode()),
]).then(() => {
  for (const id of ['#confetti', '#ball'])
    Object.assign($(id).style, { width: `${W}px`, height: `${H}px` });
  [$('#confetti').width, $('#confetti').height] = [W, H];
  seek(Number(q.get('t') ?? 0));
});
Object.assign(window, { seek, ready, DURATION });

if (q.has('play')) {
  await ready;
  const start = performance.now();
  const step = () => {
    seek(((performance.now() - start) / 1000) % DURATION);
    requestAnimationFrame(step);
  };
  step();
}
