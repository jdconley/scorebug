import { Resvg } from '@resvg/resvg-js';
import {
  SCOREBUG_FONT_FAMILY,
  SCOREBUG_FONT_FILES,
  scorebugFontMetrics,
} from '../scorebug/fonts.js';
import { escapeXml } from '../scorebug/layout.js';
import type { Sprite } from './canvas.js';
import { mix, LIGHT, INK, type Rgb } from './color.js';

/**
 * Vector art rasterized once with resvg (the scorebug's rasterizer and fonts),
 * then drawn every frame by the canvas as premultiplied bitmaps.
 */
const options = {
  font: {
    fontFiles: Object.values(SCOREBUG_FONT_FILES),
    loadSystemFonts: false,
    defaultFontFamily: SCOREBUG_FONT_FAMILY,
  },
  background: 'rgba(0,0,0,0)',
};

function rasterize(svg: string): Sprite {
  const image = new Resvg(svg, options).render();
  return { width: image.width, height: image.height, data: image.pixels };
}

const hex = (color: Rgb) =>
  `#${color
    .map((channel) =>
      Math.round(Math.max(0, Math.min(255, channel)))
        .toString(16)
        .padStart(2, '0'),
    )
    .join('')}`;

/**
 * Our volleyball: three swirling bands of panels around a pinwheel, the classic
 * build of a real ball drawn flat. `accent` colors one panel in each band.
 * Diameter in pixels; the sprite has a 1 px transparent margin for clean edges.
 */
export function volleyballSprite(diameter: number, accent: Rgb): Sprite {
  const size = Math.max(8, Math.ceil(diameter) + 2);
  const r = 100;
  const white = hex(LIGHT);
  const tints = [hex(accent), hex(mix(accent, INK, 0.3)), hex(accent)];
  const centers = [0, 1, 2].map((k) => {
    const angle = (k * 2 * Math.PI) / 3 - Math.PI / 2;
    return { x: r * Math.cos(angle), y: r * Math.sin(angle) };
  });
  // Three discs of radius r, each through the ball's center, overlap pairwise;
  // panel k is disc k minus disc k+1, which tiles the ball as a pinwheel.
  const masks: string[] = [];
  const panels: string[] = [];
  centers.forEach((center, k) => {
    const next = centers[(k + 1) % 3]!;
    masks.push(
      `<mask id="p${k}" maskUnits="userSpaceOnUse" x="-110" y="-110" width="220" height="220">` +
        `<circle cx="${center.x}" cy="${center.y}" r="${r}" fill="#fff"/>` +
        `<circle cx="${next.x}" cy="${next.y}" r="${r}" fill="#000"/></mask>`,
    );
    // Inside panel k the distance to disc k+1's center runs from r (the seam
    // through the middle) to 2r (the far rim): three strips parallel to that seam.
    const ring = (radius: number, attributes: string) =>
      `<circle cx="${next.x}" cy="${next.y}" r="${radius}" ${attributes}/>`;
    panels.push(
      `<g mask="url(#p${k})">` +
        ring(2 * r, `fill="${white}"`) +
        ring((r * 5) / 3, `fill="${tints[k]}"`) +
        ring((r * 4) / 3, `fill="${white}"`) +
        [(r * 5) / 3, (r * 4) / 3, r]
          .map((radius) =>
            ring(radius, 'fill="none" stroke="#0B0D10" stroke-opacity="0.35" stroke-width="2.6"'),
          )
          .join('') +
        '</g>',
    );
  });
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" viewBox="-102 -102 204 204">` +
    `<defs>${masks.join('')}<clipPath id="ball"><circle r="100"/></clipPath></defs>` +
    `<g clip-path="url(#ball)"><circle r="100" fill="${white}"/>${panels.join('')}</g>` +
    '</svg>';
  return rasterize(svg);
}

/**
 * Light and shadow for a ball of `diameter`, drawn over the spinning panels
 * without rotating, so the highlight stays put while the ball turns.
 */
export function ballShadeSprite(diameter: number): Sprite {
  const size = Math.max(8, Math.ceil(diameter) + 2);
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" viewBox="-102 -102 204 204">` +
    '<defs><radialGradient id="shade" cx="0.36" cy="0.3" r="0.78" fx="0.3" fy="0.24">' +
    '<stop offset="0" stop-color="#FFFFFF" stop-opacity="0.5"/>' +
    '<stop offset="0.3" stop-color="#FFFFFF" stop-opacity="0.08"/>' +
    '<stop offset="0.62" stop-color="#0B0D10" stop-opacity="0"/>' +
    '<stop offset="0.9" stop-color="#0B0D10" stop-opacity="0.3"/>' +
    '<stop offset="1" stop-color="#0B0D10" stop-opacity="0.5"/>' +
    '</radialGradient></defs>' +
    '<circle r="100" fill="url(#shade)"/>' +
    '<circle r="99.2" fill="none" stroke="#0B0D10" stroke-opacity="0.4" stroke-width="1.6"/>' +
    '</svg>';
  return rasterize(svg);
}

export function textSprite(text: string, size: number, fill: Rgb, spacing = 0): Sprite {
  const width = scorebugFontMetrics()[700].width(text, size, spacing);
  const pad = Math.ceil(size * 0.25);
  const w = Math.ceil(width + 2 * pad);
  const h = Math.ceil(size * 1.3 + 2 * pad);
  const capHeight = scorebugFontMetrics()[700].capHeight * size;
  const baseline = h / 2 + capHeight / 2;
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}">` +
    `<filter id="s" x="-20%" y="-40%" width="140%" height="180%"><feDropShadow dx="0" dy="${size * 0.04}" stdDeviation="${size * 0.06}" flood-color="#000" flood-opacity="0.55"/></filter>` +
    `<text x="${w / 2}" y="${baseline}" text-anchor="middle" font-family="${SCOREBUG_FONT_FAMILY}" font-weight="700" ` +
    `font-size="${size}" letter-spacing="${spacing}" fill="${hex(fill)}" filter="url(#s)">${escapeXml(text)}</text></svg>`;
  return rasterize(svg);
}

/**
 * A feathered wing about `length` pixels long. The right wing's root is at the
 * left of the sprite, low, sweeping up and out to its tip; the left wing is its
 * mirror image.
 */
export function wingSprite(length: number, side: 'left' | 'right'): Sprite {
  const w = Math.ceil(length) + 4;
  const h = Math.ceil(length * 0.62) + 4;
  const flip = side === 'left' ? ` transform="translate(${w} 0) scale(-1 1)"` : '';
  const k = length / 100;
  // Leading edge arcs up to the tip; three rounded feathers form the trailing edge.
  const feathers =
    'M 0 56 C 18 30, 52 6, 98 2 C 96 14, 88 22, 76 26 C 84 30, 82 40, 66 42 ' +
    'C 72 48, 66 56, 50 56 C 54 62, 44 68, 30 64 C 18 66, 6 64, 0 56 Z';
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}">` +
    '<defs><linearGradient id="g" x1="0" y1="1" x2="1" y2="0">' +
    '<stop offset="0" stop-color="#C9CED6"/><stop offset="0.6" stop-color="#F2F4F7"/><stop offset="1" stop-color="#FFFFFF"/>' +
    '</linearGradient></defs>' +
    `<g${flip}><g transform="translate(2 2) scale(${k})">` +
    `<path d="${feathers}" fill="url(#g)" stroke="#0B0D10" stroke-opacity="0.35" stroke-width="${1.6 / k}"/>` +
    `<path d="M 14 54 C 34 40, 56 28, 80 22 M 22 58 C 38 50, 50 46, 62 44" fill="none" stroke="#9AA3AE" stroke-width="${1.4 / k}" stroke-linecap="round"/>` +
    '</g></g></svg>';
  return rasterize(svg);
}
