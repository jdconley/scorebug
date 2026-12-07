/** Linear-ish RGB triples in 0–255; the renderer works in display space like the scorebug. */
export type Rgb = readonly [number, number, number];

/** The scorebug's own colors (see scorebug/layout.ts). */
export const INK: Rgb = rgb('#0B0D10');
export const LIGHT: Rgb = rgb('#F2F4F7');
export const SERVE: Rgb = rgb('#FACC15');

/**
 * The accents the riffs draw with, serve yellow first. Picked to sit beside it
 * on ink: saturated enough to glow, never neon.
 */
export const ACCENTS: readonly Rgb[] = [
  SERVE,
  rgb('#38BDF8'),
  rgb('#F97316'),
  rgb('#A78BFA'),
  rgb('#34D399'),
  rgb('#F472B6'),
];

function rgb(hex: string): Rgb {
  const match = /^#?([0-9a-f]{6})$/i.exec(hex);
  if (!match) throw new Error('screensaver_color');
  const value = parseInt(match[1]!, 16);
  return [(value >> 16) & 255, (value >> 8) & 255, value & 255];
}

export const mix = (a: Rgb, b: Rgb, t: number): Rgb => [
  a[0] + (b[0] - a[0]) * t,
  a[1] + (b[1] - a[1]) * t,
  a[2] + (b[2] - a[2]) * t,
];
