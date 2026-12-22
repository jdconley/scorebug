// The sizzle film as a pure function of time: seek(t) draws the frame at t seconds. render.mjs
// steps it frame by frame; open film.html?play in a browser to watch it, or ?t=12.5 for one frame.
// ?clean leaves out the words, for the website's clips.
// The cut sits on a 120 BPM grid (a beat every 0.5 s) shared with music.py.
import { Ball } from './ball.js';

const q = new URLSearchParams(location.search);
const FORMATS = { wide: [1920, 1080], tall: [1080, 1920], feed: [1080, 1350] };
const format = q.get('format') ?? 'wide';
const [W, H] = FORMATS[format];
const wide = format === 'wide';
const tall = format === 'tall';
const u = W / (wide ? 1920 : 1080);
export const DURATION = 37;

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
const low = { x: L, size: pick(150, 134, 134), shadow: 1 };
const blocks = [
  [
    0,
    2,
    [
      ['THREE MATCHES.', -0.1],
      ['BAD SIGNAL.', 0.5],
      ['ONE STREAM.', 1, 'or'],
    ],
    { x: L, y: pick(130, 540, 270), size: pick(290, 158, 158) },
  ],
  [
    2,
    4,
    [
      ['BUILT FOR', 2],
      ['TOURNAMENT', 2.5],
      ['DAY.', 3, 'red'],
    ],
    { x: L, y: pick(110, 520, 250), size: pick(300, 200, 200) },
  ],
  [
    4.4,
    8,
    [
      ['START ONCE.', 4.5],
      ['STREAM ALL DAY.', 6],
    ],
    { ...low, y: pick(760, 1190, 1000) },
  ],
  [8.4, 10, [['THE SIGNAL DROPS.', 8.5]], { ...low, y: pick(860, 1330, 1130) }],
  [10, 12, [['YOU STAY ON.', 10, 'or']], { ...low, y: pick(860, 1330, 1130) }],
  [
    12.4,
    16,
    [
      ['MIC’S OFF.', 12.5],
      ['SHOW’S ON.', 13, 'or'],
    ],
    { x: pick(1080, 70, 70), y: pick(300, 390, 100), size: pick(178, 225, 205) },
  ],
  [
    16.1,
    20,
    [
      ['EVERY MATCH', 16.25],
      ['SAVES', 16.5, 'or'],
      ['ITSELF.', 16.75, 'or'],
    ],
    { x: L, y: pick(250, 300, 60), size: pick(160, 190, 176) },
  ],
  [
    18.4,
    20,
    [['EVEN WITH NO SIGNAL.', 18.5]],
    { x: L, y: pick(760, 1530, 1200), size: pick(84, 96, 88) },
  ],
  [
    20.2,
    22,
    wide
      ? [['ONE PERSON RUNS IT ALL.', 20.5]]
      : [
          ['ONE PERSON', 20.5],
          ['RUNS IT ALL.', 20.75, 'or'],
        ],
    wide ? { y: 64, size: 180, center: 1 } : { x: L, y: tall ? 400 : 90, size: 200 },
  ],
  [
    22.2,
    24,
    [
      ['SCORE IT.', 22.25],
      ['SEE THE SHOT.', 23],
      ['ON YOUR WRIST.', 23.25, 'or'],
    ],
    { x: L, y: pick(290, 260, 50), size: pick(158, 166, 140), center: !wide },
  ],
  [
    24,
    28,
    [
      ...(wide
        ? [
            ['PASTE', 24.1],
            ['THE LINK.', 24.25],
          ]
        : [['PASTE THE LINK.', 24.1]]),
      ['GET THE', 26],
      ['SCHEDULE.', 26, 'or'],
    ],
    { x: L, y: pick(170, 290, 60), size: pick(190, 160, 150) },
  ],
  [
    28,
    29.98,
    [
      ['SET', 28],
      ['POINT', 28.5, 'red'],
    ],
    { y: pick(230, 690, 470), size: pick(340, 340, 260), center: 1, shadow: 1 },
  ],
].map(([a, b, lines, o]) => {
  const el = document.createElement('div');
  el.className = `block${o.center ? ' center' : ''}${o.shadow ? ' shadow' : ''}`;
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

// The scoreboard's place in the transparent 4K overlay: [left, top, width, height].
const BAR = [64, 60, 1040, 476];
const bugs = {};
/** Place a scoreboard where the stream draws it (wide), or larger near the top (tall, feed). */
function placeBug(src, pop) {
  const el = $('#bug');
  if (el.dataset.src !== src) {
    el.src = bugs[src].src;
    el.dataset.src = src;
  }
  const [x, y, w, h] = BAR;
  const k = wide ? 0.5 : 620 / w;
  el.style.cssText = `width:${w * k}px;height:${h * k}px;left:${wide ? x * k : 60}px;top:${wide ? y * k : tall ? 370 : 160}px;transform:scale(${1 + pop * 0.1})`;
}

/** The stream's status, as the app shows it. `at` is how long it has run, in seconds. */
const HOURS = [
  [4, 8, 14 * 60 + 8],
  [8, 12, 31 * 60 + 20],
  [12, 16, 3600 + 52 * 60 + 5],
  [28, 30, 7 * 3600 + 34 * 60 + 41],
];
const GOOD = ['Good · 1080p', '#34c759'];
const FAIR = ['Fair · 540p', '#ffb020'];
function status(t) {
  const el = $('#status');
  const scene = HOURS.find(([a, b]) => t >= a && t < b);
  show(el, !!scene);
  if (!scene) return;
  const s = Math.floor(scene[2] + t - scene[0]);
  const two = (n) => String(n).padStart(2, '0');
  $('#clock').textContent =
    `${Math.floor(s / 3600)}:${two(Math.floor(s / 60) % 60)}:${two(s % 60)}`;
  const health =
    t >= 12 && t < 16
      ? null
      : t >= 9 && t < 11
        ? ['No signal', '#ff453a']
        : (t >= 8.5 && t < 9) || (t >= 11 && t < 11.5)
          ? FAIR
          : GOOD;
  $('#health').textContent = health?.[0] ?? '';
  $('#health').style.display = el.querySelector('i').style.display = health ? '' : 'none';
  el.querySelector('i').style.background = health?.[1];
  const punch = Math.max(hit(t, 9, 0.4), hit(t, 11, 0.4));
  // Between matches it sits in the picture; elsewhere it's above the scoreboard.
  const right = wide || (t >= 12 && t < 16);
  const top = t >= 12 && t < 16 ? pick(60, 890, 570) : pick(60, 270, 64);
  el.style.cssText += `;font-size:${pick(38, 38, 36) * u}px;${right ? `right:${(wide ? 60 : 70) * u}px;left:auto` : `left:${60 * u}px;right:auto`};top:${top * u}px;transform-origin:${right ? '100%' : '0'} 50%;transform:scale(${1 + punch * 0.25})`;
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

const HOLD = 9; // the signal goes; the last picture holds
const RESUME = 11;
/** The second rally: a set that hangs where the signal drops, and a spike once it's back. */
function rally2(t) {
  if (t < RESUME) return arc(at(Math.min(t, HOLD), 8, 9.6), [1090, 720, 110], [700, 320, 46], 200);
  if (t < 11.4) return arc(at(t, 11, 11.4), [640, 170, 46], [360, 548, 28], 0);
  return arc(at(t, 11.4, 12), [360, 548, 28], [40, 440, 24], 120);
}

// --- between matches ----------------------------------------------------------------------------
const breakFrames = [];
const breakCanvas = $('#break').getContext('2d');
/** The stream's own screensaver, from 2 s before the volleyball hits the corner on the beat at 14. */
function between(t) {
  const i = clamp(Math.floor((t - 12) * 30 + 1e-6), 0, breakFrames.length - 1);
  breakCanvas.drawImage(breakFrames[i], 0, 0);
  const el = $('#break');
  const w = pick(W, 1000, 1000);
  const [sx, sy] = shake(t, 14, 16 * u);
  el.style.cssText = `inset:auto;width:${w}px;height:${(w * 9) / 16}px;left:${(W - w) / 2 + sx}px;top:${pick(0, 860, 540) + sy}px;border-radius:${wide ? 0 : 28}px;box-shadow:${wide ? 'none' : '0 0 0 3px #2a3038, 0 40px 90px rgba(0,0,0,.6)'}`;
}

// --- every match saved --------------------------------------------------------------------------
const CLIPS = [
  ['Mustangs', '0904', '47:12', '20% 50%'],
  ['Cyclones', '1121', '52:38', '75% 40%'],
  ['Hawks', '1546', '58:05', '45% 70%'],
].map(([team, time, length, focus], i) => {
  const el = document.createElement('div');
  el.className = 'clip';
  const h = pick(224, 176, 168) * u;
  el.style.cssText = `left:${pick(950, 70, 70) * u}px;top:${pick(166 + i * 262, 920 + i * 200, 610 + i * 192) * u}px;width:${pick(890, 940, 940) * u}px;height:${h}px;font-size:${pick(56, 66, 64) * u}px`;
  el.innerHTML = `<div class="thumb"><img src="assets/gym.jpg" style="object-position:${focus};transform:scale(1.5);transform-origin:${focus}"><i>${length}</i></div><p><small>2026-12-19 ${time}</small>Wildcats vs ${team}</p>`;
  $('#s-save').append(el);
  return { el, start: 17 + i / 2 };
});
function save(t) {
  for (const { el, start } of CLIPS) {
    const p = at(t, start - 0.05, start + 0.35);
    show(el, p > 0);
    el.style.transform = `translateX(${(1 - expo(p)) * 500 * u}px) scale(${mix(0.9, 1, back(p))})`;
  }
}

// --- the schedule, from a link --------------------------------------------------------------------
const ASK = ['Add my team’s matches from ', 'the tournament page', ' to Scorebug.'];
const MATCHES = [
  ['9:00', 'Mustangs', '#f97316', 'Court 4'],
  ['11:20', 'Cyclones', '#22c55e', 'Court 2'],
  ['3:45', 'Hawks', '#7c3aed', 'Court 1'],
].map(([time, team, color, court], i) => {
  const el = document.createElement('div');
  el.className = 'match';
  el.style.cssText = `--c:${color};left:${pick(960, 70, 70) * u}px;top:${pick(480 + i * 146, 1130 + i * 150, 830 + i * 146) * u}px;width:${pick(850, 940, 940) * u}px;height:${124 * u}px;padding:0 ${36 * u}px;gap:${30 * u}px;font-size:${pick(58, 62, 62) * u}px`;
  el.innerHTML = `<time style="width:${100 * u}px">${time}</time><p>Wildcats vs ${team}</p><small>${court}</small>`;
  $('#s-agent').append(el);
  return { el, start: 26 + i / 2 };
});
function agent(t) {
  const ask = $('#ask');
  ask.style.cssText = `font-size:${pick(44, 48, 46) * u}px;left:${pick(960, 70, 70) * u}px;top:${pick(190, 850, 540) * u}px;width:${pick(850, 940, 940) * u}px;transform-origin:0 0;transform:scale(${Math.max(0.001, back(at(t, 24.35, 24.65)))})`;
  let left = Math.floor(at(t, 24.6, 25.6) * ASK.join('').length);
  const parts = ASK.map((part) => {
    const shown = part.slice(0, Math.max(0, left));
    left -= part.length;
    return `${shown}<span style="opacity:0">${part.slice(shown.length)}</span>`;
  });
  ask.querySelector('p').innerHTML = `${parts[0]}<u>${parts[1]}</u>${parts[2]}`;
  for (const { el, start } of MATCHES) {
    const p = at(t, start - 0.05, start + 0.35);
    show(el, p > 0);
    el.style.transform = `translateY(${(1 - expo(p)) * 160 * u}px) scale(${mix(0.86, 1, back(p))})`;
  }
}

// --- devices ------------------------------------------------------------------------------------
const appFrames = [];
const APP_FROM = 51; // the first extracted frame of the app recording (30 fps)
const app = $('#app').getContext('2d');
function phone(t) {
  // The recording's second point lands at 4.9 s; play it so it lands on the beat at 21.
  const source = 4.9 + (t - 21) * 1.05;
  const frame = clamp(Math.round(source * 30) - APP_FROM, 0, appFrames.length - 1);
  app.drawImage(appFrames[frame], 0, 0);
  const k = pick(0.74, 0.52, 0.52) * u;
  const el = $('#phone');
  el.style.setProperty('--k', `${k}px`);
  // Starts as the whole picture, then pulls back into the phone.
  const p = inOut(at(t, 20, 20.6));
  const fill = Math.max(W / (1920 * k), H / (886 * k)) * 1.04;
  const cx = mix(W / 2, pick(960, 540, 540) * u, p);
  const cy = mix(H / 2, pick(670, 1120, 830) * u, p);
  const drift = at(t, 20.6, 22);
  el.style.left = `${cx - 960 * k}px`;
  el.style.top = `${cy - 443 * k}px`;
  el.style.transform = `scale(${mix(fill, 1 + drift * 0.04, p)}) rotateY(${p * mix(-22, 10, drift)}deg) rotateX(${p * mix(11, 6, drift)}deg) rotateZ(${p * mix(-3, 1, drift)}deg)`;
  // A thumb on the side that scored.
  const x = 0.2;
  const s = at(t, 20.94, 21.45);
  const tap = $('#tap');
  const d = 150 * k * (0.5 + expo(s));
  tap.style.cssText = `width:${d}px;height:${d}px;left:${x * 1920 * k - d / 2}px;top:${0.62 * 886 * k - d / 2}px;opacity:${s > 0 ? 1 - s : 0}`;
}

function watch(t) {
  const el = $('#watch');
  const k = pick(1.34, 1.3, 1.02) * u;
  el.style.setProperty('--k', `${k}px`);
  const p = inOut(at(t, 22, 22.5));
  const drift = at(t, 22.5, 24);
  const x = mix(0, pick(480, 0, 0) * u, p);
  const y = mix(0, pick(0, 240, 175) * u, p);
  el.style.transform = `translate(-50%,-50%) translate(${x}px,${y}px) scale(${mix(pick(3.4, 2.6, 2.6), 1 + drift * 0.05, p)}) rotateY(${p * mix(-26, -14, drift)}deg) rotateZ(${p * mix(9, 6, drift)}deg)`;
  const swipe = inOut(at(t, 22.85, 23.15));
  $('#page-score').style.transform = `translateX(${swipe * -100}%)`;
  $('#page-stream').style.transform = `translateX(${(1 - swipe) * 100}%)`;
  $('#wrist').textContent = t < 22.5 ? 23 : 24;
  $('.tile.blue').style.filter = `brightness(${1 + hit(t, 22.5, 0.3) * 0.5})`;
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
  const s = t - 30;
  if (s < 0 || t > 33.1) return;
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
  el.src ||= bugs['hawks-25-22'].src;
  const [, , w, h] = BAR;
  const k = (pick(mix(1280, 980, inOut(at(t, 30.75, 31.15))), 940, 900) * u) / w;
  const up = inOut(at(t, 30.75, 31.15));
  const [sx, sy] = shake(t, 30, 34 * u);
  el.style.cssText = `width:${w * k}px;height:${h * k}px;left:${(W - w * k) / 2}px;top:${mix(H / 2 - (h * k) / 2, pick(90, 430, 180) * u, up)}px;transform:translate(${sx}px,${sy}px) scale(${mix(1.5, 1, expo(at(t, 30, 30.4)))})`;
  const chat = $('#chat');
  show(chat, t >= 30.95);
  chat.style.cssText += `;font-size:${pick(66, 64, 60) * u}px;left:${pick(470, 90, 90) * u}px;top:${pick(620, 960, 690) * u}px`;
  const [first, second] = chat.querySelectorAll('p');
  for (const [el, start] of [
    [first, 31],
    [second, 31.75],
  ])
    el.style.transform = `scale(${Math.max(0.001, back(at(t, start, start + 0.25)))})`;
  chat.querySelector('small').style.opacity = at(t, 31, 31.15);
}

function end(t) {
  const pop = (a, d = 0.35) => Math.max(0.001, back(at(t, a, a + d)));
  const rise = (a) =>
    `opacity:${at(t, a, a + 0.2)};transform:translateY(${(1 - expo(at(t, a, a + 0.4))) * 60 * u}px)`;
  const d = pick(270, 330, 290) * u;
  $('#icon').style.cssText = `width:${d}px;height:${d}px;transform:scale(${pop(33)})`;
  $('#mark').style.cssText =
    `font-size:${pick(220, 162, 162) * u}px;margin-top:${pick(44, 60, 44) * u}px;${rise(33.5)}`;
  $('#offer').style.cssText =
    `font-size:${pick(84, 78, 78) * u}px;margin-top:${pick(10, 16, 10) * u}px;${rise(34)}`;
  $('#cta').style.cssText =
    `font-size:${pick(42, 42, 40) * u}px;gap:${42 * u}px;margin-top:${pick(56, 80, 56) * u}px;${rise(34.5)}`;
}

// --- the ball -----------------------------------------------------------------------------------
const ball = new Ball($('#ball'), W, H);
/** Where the ball is at t, [x, y, radius] in stage pixels, or null when it's out of the shot. */
function ballAt(t) {
  const r0 = pick(150, 125, 125) * u;
  // Tossed up beside the opening lines, then hit straight at the camera.
  const tossX = pick(1240, 760, 760) * u;
  const tossY = pick(850, 1040, 770) * u;
  if (t >= 2.95 && t < 3.7) {
    const p = at(t, 2.95, 3.7);
    return [tossX, mix(H + r0, tossY, out(p)), r0];
  }
  if (t >= 3.7 && t < 4) {
    const p = at(t, 3.7, 4) ** 2.6;
    return [mix(tossX, W / 2, p), mix(tossY, H / 2, p), mix(r0, Math.hypot(W, H) * 0.62, p)];
  }
  if (t >= 4 && t < 6.4) return inGym(rally(t));
  if (t >= 8 && t < 12) return inGym(rally2(t));
  // Set point: it hangs, then comes down on the camera.
  const hangY = pick(560, 1010, 735) * u;
  if (t >= 28 && t < 29.7) {
    const p = at(t, 28, 29.7);
    return [
      pick(1610, 540, 540) * u,
      hangY - Math.sin(p * Math.PI) * 60 * u + pick(0, 570, 470) * u,
      pick(190, 180, 150) * u,
    ];
  }
  if (t >= 29.7 && t < 30) {
    const p = at(t, 29.7, 30) ** 2.6;
    return [
      mix(pick(1610, 540, 540) * u, W / 2, p),
      mix(hangY + pick(0, 570, 470) * u, H / 2, p),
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

const SCENES = [
  ['#s-gym', 4, 12],
  ['#s-break', 12, 16, between],
  ['#s-save', 16, 20, save],
  ['#s-phone', 20, 22, phone],
  ['#s-watch', 22, 24, watch],
  ['#s-agent', 24, 28, agent],
  ['#s-gym', 28, 30],
  ['#s-win', 30, 33, win],
  ['#s-end', 33, DURATION + 1, end],
];
export function seek(t) {
  // Children that show themselves would otherwise outlive their scene.
  for (const [id] of SCENES) $(id).style.display = 'none';
  const [id, , , draw] = SCENES.find(([, a, b]) => t >= a && t < b) ?? [];
  if (id) $(id).style.display = '';
  const winning = t >= 30 && t < 33;
  $('#ground').style.background = winning ? '#1d4ed8' : '#0b0d10';
  show($('#lines'), !winning);
  const [g1, g2] = document.querySelectorAll('.glow');
  g1.style.transform = `translate(${Math.sin(t * 0.5) * 60 * u}px,${Math.cos(t * 0.4) * 50 * u}px)`;
  g2.style.transform = `translate(${Math.cos(t * 0.45) * 60 * u}px,${Math.sin(t * 0.6) * 50 * u}px)`;

  if (id === '#s-gym') {
    const held = t >= HOLD && t < RESUME;
    let filter = '';
    if (t < 8) {
      const [a, b] = [shake(t, 4, 30 * u), shake(t, 5.7, 14 * u)];
      camera(mix(1.16, 1.02, out(at(t, 4, 8))), pick(836, 640, 640), 470, [
        a[0] + b[0],
        a[1] + b[1],
      ]);
      placeBug(t < 6 ? 'mustangs-21-19' : 'mustangs-22-19', hit(t, 6, 0.5));
    } else if (t < 12) {
      // The picture softens, then holds; the camera moves on when the signal is back.
      const live = held ? HOLD : t;
      camera(1.24 - (live - 8) * 0.03, pick(760, 700, 700), 430, shake(t, RESUME, 18 * u));
      placeBug(t < 10 ? 'mustangs-22-19' : 'mustangs-23-19', hit(t, 10, 0.5) * 1.6);
      const soft = held ? 2.5 : t >= 8.5 && t < 11.5 ? 2.5 : 0;
      filter = soft ? `blur(${soft}px)` : '';
      if (held) filter += ' saturate(0.25) brightness(0.72)';
    } else {
      camera(1.2 + (t - 28) * 0.05, 560, 330);
      placeBug('hawks-24-22', Math.max(hit(t, 28, 0.3), hit(t, 29, 0.3)));
      filter = 'brightness(0.34) saturate(0.7)';
    }
    $('#gym').style.filter = filter;
    $('#gym-shade').style.background =
      t >= 28
        ? 'radial-gradient(closest-side, transparent, rgba(5,7,12,.75))'
        : `linear-gradient(transparent 52%, rgba(5,7,12,${0.86 * (t < 8 ? at(t, 4.3, 4.8) : 1)}))`;
  }
  draw?.(t);
  status(t);
  party(t);
  type(t);

  const pos = ballAt(t);
  const prev = ballAt(t - 1 / 60) ?? pos;
  const jump = pos && Math.abs(pos[2] - prev[2]) > pos[2] * 0.5;
  const spin = t >= HOLD && t < RESUME ? HOLD : t;
  $('#ball').style.filter = t >= HOLD && t < RESUME ? 'saturate(0.25) brightness(0.72)' : '';
  ball.draw(pos, jump ? pos : prev, spin * (t >= 28 && t < 29.7 ? 1.6 : 5));

  const flash = Math.max(
    hit(t, 4, 0.3),
    hit(t, RESUME, 0.25) * 0.5,
    hit(t, 30, 0.35),
    hit(t, 33, 0.3) * 0.8,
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
  ...['mustangs-21-19', 'mustangs-22-19', 'mustangs-23-19', 'hawks-24-22', 'hawks-25-22'].map((n) =>
    crop(n, BAR),
  ),
  ...Array.from({ length: 121 }, async (_, i) => {
    breakFrames[i] = await load(`assets/break/${String(i + 1).padStart(3, '0')}.jpg`);
  }),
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
if (q.has('clean')) $('#type').style.display = $('#gym-shade').style.display = 'none';

if (q.has('play')) {
  await ready;
  const start = performance.now();
  const step = () => {
    seek(((performance.now() - start) / 1000) % DURATION);
    requestAnimationFrame(step);
  };
  step();
}
