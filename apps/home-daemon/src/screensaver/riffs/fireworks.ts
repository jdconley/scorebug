import { LIGHT, mix, type Rgb } from '../color.js';
import { pick, random, range } from '../random.js';
import { clamp01, easeOutCubic, inkBackdrop, type RiffDefinition } from '../riff.js';

/**
 * Fireworks over the court: shells rise on a loose beat, burst in the accent
 * colors (some two-tone, some with a crackling white halo), and the sparks
 * drift down under drag and gravity. Each shell and spark is closed-form in
 * its age, so a frame only looks at the shells alive at `t`.
 */
const BEAT = 0.75;
const RISE = 1.15;
const LIFE = 3.6;
const SPARKS = 110;
const DRAG = 1.5;
const GRAVITY = 210;
const TRAIL = 0.24;

export const fireworks: RiffDefinition = {
  name: 'fireworks',
  create(context) {
    const { width, height, scale, seed, palette } = context;
    const background = inkBackdrop(context);
    const gravity = GRAVITY * scale;

    const shell = (index: number) => {
      const launch = index * BEAT + range(0, 0.7, seed, 1, index);
      const color = palette[pick(palette.length, seed, 2, index)]!;
      const style = random(seed, 3, index);
      return {
        launch,
        x: range(0.14, 0.86, seed, 4, index) * width,
        apex: range(0.16, 0.42, seed, 5, index) * height,
        drift: range(-60, 60, seed, 6, index) * scale,
        power: range(520, 760, seed, 7, index) * scale,
        color,
        inner: style < 0.35 ? palette[pick(palette.length, seed, 8, index)]! : color,
        crackle: style > 0.78,
      };
    };

    /** Spark offset from the burst point after `age` seconds: drag-limited throw under gravity. */
    const fly = (vx: number, vy: number, age: number) => {
      const travel = (1 - Math.exp(-DRAG * age)) / DRAG;
      return {
        x: vx * travel,
        y: (vy + gravity / DRAG) * travel - (gravity / DRAG) * age,
      };
    };

    return {
      draw(canvas, t) {
        canvas.copyFrom(background);
        const last = Math.floor(t / BEAT) + 1;
        const first = Math.max(0, Math.floor((t - RISE - LIFE) / BEAT) - 1);
        for (let index = first; index <= last; index++) {
          const s = shell(index);
          const age = t - s.launch;
          if (age < 0) continue;
          const startY = height + 10 * scale;
          if (age < RISE) {
            // The climb: a bright head with a short fading tail, slowing toward the apex.
            const at = (a: number) => {
              const p = easeOutCubic(a / RISE);
              return { x: s.x + s.drift * p, y: startY + (s.apex - startY) * p };
            };
            const head = at(age);
            const tail = at(Math.max(0, age - 0.12));
            canvas.line(
              tail.x,
              tail.y,
              head.x,
              head.y,
              3 * scale,
              mix(s.color, LIGHT, 0.6),
              0.7,
              true,
            );
            canvas.glow(head.x, head.y, 14 * scale, LIGHT, 0.5);
            continue;
          }
          const burstAge = age - RISE;
          if (burstAge > LIFE) continue;
          const cx = s.x + s.drift;
          const cy = s.apex;
          if (burstAge < 0.35)
            canvas.glow(cx, cy, 420 * scale, s.color, 0.45 * (1 - burstAge / 0.35) ** 2);
          const fade = (1 - burstAge / LIFE) ** 0.9;
          for (let spark = 0; spark < SPARKS; spark++) {
            const angle =
              (spark / SPARKS) * Math.PI * 2 + range(-0.05, 0.05, seed, 9, index, spark);
            const inner = spark % 2 === 1 && s.inner !== s.color;
            // A spherical shell seen from the side: projected speed sin θ with cos θ uniform.
            const depth = range(-0.92, 0.92, seed, 10, index, spark);
            const speed = s.power * (inner ? 0.55 : 1) * Math.sqrt(1 - depth * depth);
            const vx = Math.cos(angle) * speed;
            const vy = Math.sin(angle) * speed;
            const head = fly(vx, vy, burstAge);
            const tail = fly(vx, vy, Math.max(0, burstAge - TRAIL));
            // Late sparks twinkle as they die.
            const twinkle =
              burstAge > LIFE * 0.55 ? 0.55 + 0.45 * Math.sin(burstAge * 31 + spark * 1.7) : 1;
            const alpha = clamp01(fade * twinkle);
            const color: Rgb = inner ? s.inner : s.color;
            canvas.line(
              cx + tail.x,
              cy + tail.y,
              cx + head.x,
              cy + head.y,
              3.2 * scale,
              color,
              alpha * 0.8,
              true,
            );
            canvas.glow(cx + head.x, cy + head.y, 9 * scale, color, alpha * 0.5);
            canvas.disc(cx + head.x, cy + head.y, 2.2 * scale, mix(color, LIGHT, 0.6), alpha, true);
          }
          if (s.crackle && burstAge > 0.8 && burstAge < 2.4) {
            // A ring of white crackles flickering where the shell burst.
            for (let pop = 0; pop < 40; pop++) {
              if (random(seed, 11, index, pop, Math.floor(burstAge * 20)) < 0.55) continue;
              const angle = range(0, Math.PI * 2, seed, 12, index, pop);
              const reach = range(0.6, 1.1, seed, 13, index, pop) * s.power * 0.55;
              const at = fly(Math.cos(angle) * reach, Math.sin(angle) * reach, burstAge);
              canvas.glow(cx + at.x, cy + at.y, 9 * scale, LIGHT, 0.9 * fade);
            }
          }
        }
      },
    };
  },
};
