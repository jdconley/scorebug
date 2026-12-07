import type { Canvas, Sprite } from '../canvas.js';
import { pick, range } from '../random.js';
import { inkBackdrop, type RiffDefinition } from '../riff.js';
import { ballShadeSprite, volleyballSprite, wingSprite } from '../sprites.js';

/**
 * Our riff on the flying-appliance screensaver: a flock of winged volleyballs
 * flaps across the frame on a long diagonal, near ones bigger and faster,
 * wrapping around off-screen. Positions are closed-form per flyer.
 */
const FLYERS = 11;
const BALL = 150;
const HEADING = (26 * Math.PI) / 180;
const FLAP_HZ = 2.1;
/** The right wing's root within its sprite, as a share of its length (see wingSprite). */
const ROOT = { x: 0.02, y: 0.58 };

export const flyers: RiffDefinition = {
  name: 'flyers',
  create(context) {
    const { width, height, scale, seed, palette } = context;
    const lights = [0, 1].map((index) => ({
      x: range(0.2, 0.8, seed, 30, index) * width,
      y: range(0.2, 0.8, seed, 31, index) * height,
      radius: 0.55 * width,
      color: palette[pick(palette.length, seed, 32, index)]!,
      strength: 0.045,
    }));
    const background = inkBackdrop(context, lights);
    const largest = BALL * 1.15 * scale;
    const balls: Sprite[] = palette.map((color) => volleyballSprite(largest, color));
    const shade = ballShadeSprite(largest);
    const wingLength = largest * 0.95;
    const right = wingSprite(wingLength, 'right');
    const left = wingSprite(wingLength, 'left');
    const margin = largest * 1.6;
    const spanX = width + 2 * margin;
    const spanY = height + 2 * margin;
    const flock = Array.from({ length: FLYERS }, (_, index) => {
      const depth = range(0.45, 1.15, seed, 1, index);
      return {
        depth,
        speed: 190 * depth * scale,
        x: range(0, spanX, seed, 2, index),
        y: range(0, spanY, seed, 3, index),
        flap: range(0, Math.PI * 2, seed, 4, index),
        rate: FLAP_HZ * range(0.85, 1.15, seed, 5, index),
        spin: range(-0.5, 0.5, seed, 6, index),
        ball: pick(balls.length, seed, 7, index),
      };
    }).sort((a, b) => a.depth - b.depth);
    const wrap = (value: number, span: number) => ((value % span) + span) % span;

    /** One wing, flapped by `angle` about its root at (rootX, rootY). */
    function wing(
      canvas: Canvas,
      sprite: Sprite,
      rootX: number,
      rootY: number,
      size: number,
      angle: number,
      mirrored: boolean,
    ) {
      const rootInX = (mirrored ? 1 - ROOT.x : ROOT.x) * sprite.width;
      const rootInY = ROOT.y * sprite.height;
      const ox = (sprite.width / 2 - rootInX) * size;
      const oy = (sprite.height / 2 - rootInY) * size;
      const cos = Math.cos(angle);
      const sin = Math.sin(angle);
      canvas.sprite(sprite, rootX + ox * cos - oy * sin, rootY + ox * sin + oy * cos, size, angle);
    }

    return {
      draw(canvas, t) {
        canvas.copyFrom(background);
        for (const flyer of flock) {
          const size = flyer.depth / 1.15;
          const travel = flyer.speed * t;
          const x = wrap(flyer.x - travel * Math.cos(HEADING), spanX) - margin;
          const y = wrap(flyer.y + travel * Math.sin(HEADING), spanY) - margin;
          const radius = (largest / 2) * size;
          // Wings beat between swept up (−) and level (+), each side mirrored.
          const beat = Math.sin(flyer.flap + t * flyer.rate * Math.PI * 2);
          const lift = -0.15 + 0.55 * beat;
          const rootY = y - radius * 0.2;
          wing(canvas, right, x + radius * 0.55, rootY, size, lift, false);
          wing(canvas, left, x - radius * 0.55, rootY, size, -lift, true);
          canvas.sprite(balls[flyer.ball]!, x, y, size, flyer.spin * t);
          canvas.sprite(shade, x, y, size);
        }
      },
    };
  },
};
