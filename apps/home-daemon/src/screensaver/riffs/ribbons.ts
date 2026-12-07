import { mix, type Rgb } from '../color.js';
import { random, range } from '../random.js';
import { fold, inkBackdrop, smoothstep, type RiffDefinition } from '../riff.js';

/**
 * Our riff on drifting polygon ribbons: two four-cornered loops whose corners
 * bounce independently around the frame, each trailing a fan of fading echoes
 * and slowly shifting through the accent palette. Corners move in closed form
 * (see `fold`), and echoes are the same loop drawn at earlier times.
 */
const SHAPES = 2;
const CORNERS = 4;
const ECHOES = 9;
const ECHO_GAP = 0.1;
const MARGIN = 40;

export const ribbons: RiffDefinition = {
  name: 'ribbons',
  create(context) {
    const { width, height, scale, seed, palette } = context;
    const background = inkBackdrop(context);
    const margin = MARGIN * scale;
    const spanX = width - 2 * margin;
    const spanY = height - 2 * margin;
    const shapes = Array.from({ length: SHAPES }, (_, shape) => ({
      corners: Array.from({ length: CORNERS }, (_, corner) => ({
        vx:
          range(110, 300, seed, shape, corner, 1) *
          scale *
          (random(seed, shape, corner, 2) < 0.5 ? -1 : 1),
        vy:
          range(90, 240, seed, shape, corner, 3) *
          scale *
          (random(seed, shape, corner, 4) < 0.5 ? -1 : 1),
        px: range(0, 2 * spanX, seed, shape, corner, 5),
        py: range(0, 2 * spanY, seed, shape, corner, 6),
      })),
      hue: range(0, palette.length, seed, shape, 7),
      drift: range(0.07, 0.12, seed, shape, 8),
    }));

    const colorOf = (shape: (typeof shapes)[number], t: number): Rgb => {
      const position = shape.hue + t * shape.drift;
      const index = Math.floor(position);
      const from = palette[((index % palette.length) + palette.length) % palette.length]!;
      const to = palette[(((index + 1) % palette.length) + palette.length) % palette.length]!;
      return mix(from, to, smoothstep(position - index));
    };

    return {
      draw(canvas, t) {
        canvas.copyFrom(background);
        // Oldest echoes first so the leading loop sits on top.
        for (let echo = ECHOES - 1; echo >= 0; echo--) {
          const at = t - echo * ECHO_GAP;
          const fade = (1 - echo / ECHOES) ** 1.7;
          for (const shape of shapes) {
            const color = colorOf(shape, at);
            const points = shape.corners.map((corner) => ({
              x: margin + fold(corner.vx * at + corner.px, spanX),
              y: margin + fold(corner.vy * at + corner.py, spanY),
            }));
            for (let index = 0; index < CORNERS; index++) {
              const a = points[index]!;
              const b = points[(index + 1) % CORNERS]!;
              if (echo < 3) canvas.line(a.x, a.y, b.x, b.y, 16 * scale, color, 0.09 * fade, true);
              canvas.line(a.x, a.y, b.x, b.y, 3.2 * scale, color, 0.95 * fade, true);
            }
          }
        }
      },
    };
  },
};
