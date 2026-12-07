import type { Canvas, Sprite } from '../canvas.js';
import { LIGHT, SERVE, mix, type Rgb } from '../color.js';
import { pick, random, range } from '../random.js';
import {
  easeOutBack,
  easeOutCubic,
  fold,
  inkBackdrop,
  smoothstep,
  type RiffContext,
  type RiffDefinition,
} from '../riff.js';
import { ballShadeSprite, textSprite, volleyballSprite } from '../sprites.js';

/**
 * Our riff on the bouncing-logo screensaver: a volleyball drifts at constant
 * speed, changes color on every wall, and a true corner hit sets off a
 * celebration. Motion is closed-form (see `fold`), so any frame is computed
 * directly and the corner hit is placed on purpose: each riff aims for one
 * corner partway through its slot, and any other near-perfect corner counts too.
 */

/** Unfolded travel `velocity·t + phase` along each axis, reflected into `length`. */
export type BounceMotion = {
  lengthX: number;
  lengthY: number;
  vx: number;
  vy: number;
  phaseX: number;
  phaseY: number;
};

/** Corner bits: 1 = right wall, 2 = bottom wall. */
export type Corner = 0 | 1 | 2 | 3;

/** Phases so the ball reaches `corner` at exactly `time` (velocities positive). */
export function aimAtCorner(
  lengthX: number,
  lengthY: number,
  vx: number,
  vy: number,
  time: number,
  corner: Corner,
): BounceMotion {
  const phase = (length: number, velocity: number, far: boolean) => {
    const period = 2 * length;
    const value = (far ? length : 0) - velocity * time;
    return ((value % period) + period) % period;
  };
  return {
    lengthX,
    lengthY,
    vx,
    vy,
    phaseX: phase(lengthX, vx, (corner & 1) === 1),
    phaseY: phase(lengthY, vy, (corner & 2) === 2),
  };
}

/** Position within [0, length] on each axis at time `t`. */
export function positionAt(motion: BounceMotion, t: number): { x: number; y: number } {
  return {
    x: fold(motion.vx * t + motion.phaseX, motion.lengthX),
    y: fold(motion.vy * t + motion.phaseY, motion.lengthY),
  };
}

type Axis = 'x' | 'y';
const axis = (motion: BounceMotion, which: Axis) =>
  which === 'x'
    ? { length: motion.lengthX, velocity: motion.vx, phase: motion.phaseX }
    : { length: motion.lengthY, velocity: motion.vy, phase: motion.phaseY };

/** Wall hits on one axis in (0, t]. */
export function bounceCount(motion: BounceMotion, which: Axis, t: number): number {
  const { length, velocity, phase } = axis(motion, which);
  return Math.max(0, Math.floor((velocity * t + phase) / length) - Math.floor(phase / length));
}

/** Time of the latest wall hit on one axis in (0, t], if any. */
export function lastBounce(motion: BounceMotion, which: Axis, t: number): number | undefined {
  if (bounceCount(motion, which, t) === 0) return undefined;
  const { length, velocity, phase } = axis(motion, which);
  return (Math.floor((velocity * t + phase) / length) * length - phase) / velocity;
}

export type CornerHit = { time: number; corner: Corner };

/**
 * True corner hits in (from, to]: an x wall and a y wall hit within `window`
 * seconds of each other (at bounce speeds, a few pixels from the exact corner).
 */
export function cornerHits(
  motion: BounceMotion,
  from: number,
  to: number,
  window = 0.05,
): CornerHit[] {
  const hits: CornerHit[] = [];
  const { lengthX, lengthY, vx, vy, phaseX, phaseY } = motion;
  const first = Math.floor((vx * Math.max(0, from) + phaseX) / lengthX) + 1;
  const last = Math.floor((vx * to + phaseX) / lengthX);
  for (let kx = first; kx <= last; kx++) {
    const tx = (kx * lengthX - phaseX) / vx;
    if (tx <= 0) continue;
    const ky = Math.round((vy * tx + phaseY) / lengthY);
    const ty = (ky * lengthY - phaseY) / vy;
    if (ty <= 0 || Math.abs(tx - ty) > window) continue;
    const time = Math.max(tx, ty);
    if (time <= from || time > to) continue;
    hits.push({ time, corner: (((kx & 1) as 0 | 1) | (((ky & 1) as 0 | 1) << 1)) as Corner });
  }
  return hits;
}

const BALL = 200;
const COLOR_BLEND = 0.18;
const CELEBRATION = 4.5;
const CONFETTI = 170;
const PUFF = 0.55;

export const bounce: RiffDefinition = {
  name: 'bounce',
  create(context: RiffContext) {
    const { scale, seed, palette, duration } = context;
    const width = context.width;
    const height = context.height;
    const diameter = BALL * scale;
    const radius = diameter / 2;
    const vx = range(225, 275, seed, 1) * scale;
    const vy = range(160, 200, seed, 2) * scale;
    const aimed = (range(0.5, 0.72, seed, 3) * duration) as number;
    const motion = aimAtCorner(
      width - diameter,
      height - diameter,
      vx,
      vy,
      aimed,
      pick(4, seed, 4) as Corner,
    );
    const background = inkBackdrop(context);
    const balls: Sprite[] = palette.map((color) => volleyballSprite(diameter, color));
    const shade = ballShadeSprite(diameter);
    const cheer = textSprite('CORNER!', 190 * scale, SERVE, 3 * scale);
    const colorOffset = pick(palette.length, seed, 5);
    const spin = (random(seed, 6) < 0.5 ? -1 : 1) * range(0.7, 1.2, seed, 7);
    const colorAt = (bounces: number) => (colorOffset + bounces) % palette.length;
    const bouncesAt = (t: number) => bounceCount(motion, 'x', t) + bounceCount(motion, 'y', t);
    const centerAt = (t: number) => {
      const position = positionAt(motion, t);
      return { x: position.x + radius, y: position.y + radius };
    };

    const confetti = Array.from({ length: CONFETTI }, (_, index) => ({
      angle: range(-0.75, 0.75, seed, 10, index),
      speed: range(500, 1750, seed, 11, index) * scale,
      length: range(12, 26, seed, 12, index) * scale,
      flip: range(6, 14, seed, 13, index),
      tilt: range(0, Math.PI * 2, seed, 14, index),
      color:
        random(seed, 15, index) < 0.18 ? LIGHT : palette[pick(palette.length, seed, 16, index)]!,
    }));

    function cornerGeometry(hit: CornerHit) {
      const right = (hit.corner & 1) === 1;
      const bottom = (hit.corner & 2) === 2;
      const cornerX = right ? width : 0;
      const cornerY = bottom ? height : 0;
      const inwardX = right ? -1 : 1;
      const inwardY = bottom ? -1 : 1;
      return { cornerX, cornerY, inwardX, inwardY };
    }

    /** Flash, shock rings and confetti, under the ball. */
    function celebrate(canvas: Canvas, hit: CornerHit, t: number) {
      const age = t - hit.time;
      const { cornerX, cornerY, inwardX, inwardY } = cornerGeometry(hit);
      // A warm flash from the corner, then shock rings.
      if (age < 0.4) {
        const flash = (1 - age / 0.4) ** 2;
        canvas.glow(cornerX, cornerY, Math.hypot(width, height) * 0.75, SERVE, 0.4 * flash);
      }
      for (let index = 0; index < 3; index++) {
        const ringAge = age - index * 0.14;
        if (ringAge <= 0 || ringAge > 1.6) continue;
        const progress = ringAge / 1.6;
        canvas.ring(
          cornerX,
          cornerY,
          easeOutCubic(progress) * 1100 * scale,
          (14 - index * 4) * scale * (1 - progress) + scale,
          index === 1 ? LIGHT : SERVE,
          0.85 * (1 - progress) ** 1.5,
          true,
        );
      }
      // Confetti: drag-limited throw under gravity, closed-form.
      const drag = 1.7;
      const gravity = 1300 * scale;
      const travel = (1 - Math.exp(-drag * age)) / drag;
      const fade = 1 - smoothstep((age - 2.8) / 1.5);
      const base = Math.atan2(inwardY * height, inwardX * width);
      for (const piece of confetti) {
        const direction = base + piece.angle;
        const x = cornerX + Math.cos(direction) * piece.speed * travel;
        const y =
          cornerY +
          (Math.sin(direction) * piece.speed + gravity / drag) * travel -
          (gravity / drag) * age;
        if (x < -40 || x > width + 40 || y < -40 || y > height + 40) continue;
        const along = piece.tilt + age * 3;
        const reach = (piece.length / 2) * Math.abs(Math.cos(piece.flip * age)) + scale;
        canvas.line(
          x - Math.cos(along) * reach,
          y - Math.sin(along) * reach,
          x + Math.cos(along) * reach,
          y + Math.sin(along) * reach,
          9 * scale,
          piece.color,
          fade,
        );
      }
    }

    /** The call-out, over the ball. */
    function callOut(canvas: Canvas, hit: CornerHit, t: number) {
      const age = t - hit.time;
      const { cornerX, cornerY, inwardX, inwardY } = cornerGeometry(hit);
      // The call-out pops in along the wall beside the corner, off the ball's way out.
      const pop = easeOutBack(age / 0.5);
      const alpha = 1 - smoothstep((age - 3.0) / 0.7);
      if (alpha > 0)
        canvas.sprite(
          cheer,
          cornerX + inwardX * (cheer.width / 2 + 330 * scale),
          cornerY + inwardY * (cheer.height / 2 + 40 * scale),
          Math.max(0.01, pop),
          inwardX * inwardY * -0.1,
          alpha,
        );
    }

    return {
      draw(canvas, t) {
        canvas.copyFrom(background);
        const bounces = bouncesAt(t);
        const color = palette[colorAt(bounces)]!;
        const hit = cornerHits(motion, t - CELEBRATION, t).at(-1);
        const sinceHit = hit ? t - hit.time : Infinity;
        const center = centerAt(t);
        if (hit) celebrate(canvas, hit, t);

        // A faint wake, then a halo in the ball's color (gold after a corner).
        for (let index = 6; index >= 1; index--) {
          const ghost = centerAt(t - index * 0.07);
          canvas.glow(ghost.x, ghost.y, radius * 1.1, color, 0.035 * (1 - index / 7));
        }
        const celebrating = Math.exp(-sinceHit * 1.2);
        canvas.glow(
          center.x,
          center.y,
          radius * 1.7,
          mix(color, SERVE, celebrating),
          0.2 + 0.55 * celebrating,
        );

        // Puffs where the ball last touched a wall.
        for (const which of ['x', 'y'] as const) {
          const at = lastBounce(motion, which, t);
          if (at === undefined || t - at > PUFF) continue;
          const touch = centerAt(at);
          const age = (t - at) / PUFF;
          const contactX = which === 'x' ? (touch.x < width / 2 ? 0 : width) : touch.x;
          const contactY = which === 'y' ? (touch.y < height / 2 ? 0 : height) : touch.y;
          canvas.ring(
            contactX,
            contactY,
            radius * (0.4 + 0.9 * easeOutCubic(age)),
            6 * scale * (1 - age) + scale,
            color,
            0.7 * (1 - age) ** 2,
            true,
          );
        }

        const angle = spin * t;
        const last = Math.max(lastBounce(motion, 'x', t) ?? -1, lastBounce(motion, 'y', t) ?? -1);
        const blend = last >= 0 ? (t - last) / COLOR_BLEND : 1;
        if (blend < 1 && bounces > 0)
          canvas.sprite(balls[colorAt(bounces - 1)]!, center.x, center.y, 1, angle);
        canvas.sprite(balls[colorAt(bounces)]!, center.x, center.y, 1, angle, smoothstep(blend));
        canvas.sprite(shade, center.x, center.y);

        if (hit) callOut(canvas, hit, t);
      },
    };
  },
};
