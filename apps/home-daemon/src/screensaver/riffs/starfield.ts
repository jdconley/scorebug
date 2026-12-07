import { LIGHT, mix, type Rgb } from '../color.js';
import { pick, random, range } from '../random.js';
import { clamp01, inkBackdrop, smoothstep, type RiffDefinition } from '../riff.js';
import { ballShadeSprite, volleyballSprite } from '../sprites.js';

/**
 * Our riff on the starfield fly-through: stars stream past in accent-tinted
 * light, the ship surges to warp and eases off on a slow rhythm, the field
 * rolls gently, and once per slot a volleyball tumbles past the camera.
 *
 * Each star's depth is a closed-form function of travelled distance, so the
 * frame needs no simulation: star i is on cycle ⌊z₀ + D(t)⌋ with a fresh
 * position per cycle.
 */
const STARS = 1100;
/** Spread of the field at the far plane, as a share of the half-frame. */
const FAR_SPREAD = 0.16;
const CRUISE = 0.07;
const SURGE = 0.13;
const SURGE_PERIOD = 26;
/** Seconds of travel smeared into each streak. */
const SHUTTER = 0.06;
const FLYBY = 3.6;
/** The flyby's closest depth (1 = where it appears) and its sideways offset from the line of flight. */
const FLYBY_NEAREST = 0.008;
const FLYBY_OFFSET = 0.018;

export const starfield: RiffDefinition = {
  name: 'starfield',
  create(context) {
    const { width, height, scale, seed, palette, duration } = context;
    const cx = width / 2;
    const cy = height / 2;
    const lights = [0, 1, 2].map((index) => ({
      x: range(0.1, 0.9, seed, 20, index) * width,
      y: range(0.15, 0.85, seed, 21, index) * height,
      radius: range(0.35, 0.6, seed, 22, index) * width,
      // Nebulae lean blue so warm accents don't muddy into brown on ink.
      color: mix(palette[pick(palette.length, seed, 23, index)]!, [70, 110, 255], 0.55),
      strength: 0.05,
    }));
    const background = inkBackdrop(context, lights);
    const white: Rgb = mix(LIGHT, [190, 215, 255], 0.35);
    const stars = Array.from({ length: STARS }, (_, index) => ({
      offset: random(seed, 1, index),
      color:
        random(seed, 2, index) < 0.14
          ? mix(palette[pick(palette.length, seed, 3, index)]!, LIGHT, 0.25)
          : white,
      size: range(0.7, 1.3, seed, 4, index),
    }));
    const phase = range(0, SURGE_PERIOD, seed, 5);
    /** Distance travelled (in depth cycles) by time t: cruise plus smooth surges. */
    const distance = (t: number) => {
      const u = t + phase;
      const w = (2 * Math.PI) / SURGE_PERIOD;
      return CRUISE * t + SURGE * (u - Math.sin(w * u) / w);
    };
    const roll = (t: number) => 0.025 * t + 0.18 * Math.sin(t / 11 + seed);
    const ballSize = 400 * scale;
    const ball = volleyballSprite(ballSize, palette[0]!);
    const shade = ballShadeSprite(ballSize);
    const flybyAt = range(0.45, 0.7, seed, 6) * duration;
    const flybyAngle = range(0, Math.PI * 2, seed, 7);

    /** Screen position of star `index` at distance `travelled`, or undefined if not yet born. */
    const project = (index: number, travelled: number, angle: number) => {
      const star = stars[index]!;
      const position = star.offset + travelled;
      const cycle = Math.floor(position);
      const depth = Math.max(0.015, 1 - (position - cycle));
      const x = range(-1, 1, seed, 8, index, cycle) * (width / 2);
      const y = range(-1, 1, seed, 9, index, cycle) * (width / 2);
      const spread = FAR_SPREAD / depth;
      const cos = Math.cos(angle);
      const sin = Math.sin(angle);
      return {
        cycle,
        depth,
        x: cx + (x * cos - y * sin) * spread,
        y: cy + (x * sin + y * cos) * spread,
      };
    };

    return {
      draw(canvas, t) {
        canvas.copyFrom(background);
        const now = distance(t);
        const before = distance(t - SHUTTER);
        const angle = roll(t);
        const previousAngle = roll(t - SHUTTER);
        for (let index = 0; index < STARS; index++) {
          const head = project(index, now, angle);
          if (head.x < -20 || head.x > width + 20 || head.y < -20 || head.y > height + 20) continue;
          const tail = project(index, before, previousAngle);
          const near = 1 - head.depth;
          // Fade in from the far plane; brighten and thicken as they close.
          const brightness =
            smoothstep((1 - head.depth) / 0.12) * clamp01(0.25 + 1.1 * near * near);
          const size = (1 + 3.2 * near ** 3) * scale * stars[index]!.size;
          const color = stars[index]!.color;
          if (tail.cycle === head.cycle) {
            // A tapered streak: a dim, thin tail into a bright head.
            const midX = (tail.x + head.x) / 2;
            const midY = (tail.y + head.y) / 2;
            canvas.line(tail.x, tail.y, midX, midY, size * 0.6, color, brightness * 0.35, true);
            canvas.line(midX, midY, head.x, head.y, size, color, brightness, true);
          } else canvas.disc(head.x, head.y, size / 2, color, brightness, true);
          if (near > 0.82) canvas.glow(head.x, head.y, size * 4, color, 0.14 * brightness);
        }

        // The flyby: grows in perspective from the vanishing point and leaves past the camera.
        const age = t - flybyAt;
        if (age > 0 && age < FLYBY) {
          // True perspective: a fixed sideways offset in the world, depth shrinking
          // geometrically, so it grows near the center and only swings wide as it passes.
          const depth = FLYBY_NEAREST ** (age / FLYBY);
          const reach = FLYBY_OFFSET / depth;
          const x = cx + Math.cos(flybyAngle) * reach * width * 0.5;
          const y = cy + Math.sin(flybyAngle) * reach * height * 0.5;
          const size = Math.min(2.2, 0.025 / depth);
          if (x > -ballSize * size && x < width + ballSize * size) {
            canvas.sprite(ball, x, y, size, age * 2.2);
            canvas.sprite(shade, x, y, size);
          }
        }
      },
    };
  },
};
