import type { NextCard } from '@scorebug/protocol';
import { fitText, svgText, type OverlaySize, type PixelRect } from '../scorebug/layout.js';

const INK = '#0B0D10';
const ACCENT = '#E5372C';
const LIGHT = '#F2F4F7';
const MUTED = '#9AA3AE';

/** The card's rectangle in the 1920x1080 design; scaled by output height for other sizes. */
const CARD = { width: 960, y: 760, height: 200 };
const DESIGN_HEIGHT = 1080;

export function cardLines(
  card: NextCard,
  now: number,
): { eyebrow: string; title: string; detail: string | null } {
  if (card.kind === 'team') return { eyebrow: 'Scorebug', title: card.name, detail: null };
  const start = card.scheduledAt === null ? NaN : Date.parse(card.scheduledAt);
  const minutes = Math.ceil((start - now) / 60_000);
  let eyebrow = 'Next';
  if (minutes > 0) {
    const hours = Math.floor(minutes / 60);
    const rest = minutes % 60;
    eyebrow += ` · in ${
      hours === 0 ? `${minutes} min` : rest === 0 ? `${hours} h` : `${hours} h ${rest} min`
    }`;
  }
  return { eyebrow, title: card.title, detail: card.detail };
}

/**
 * The Next card at the output size: a rounded dark panel centred in the lower third.
 * Rect rounding rule: the 1920x1080 design rect (480,760,960x200) is scaled by
 * height/1080 (centred horizontally) and each of x, y, width, height is rounded to the nearest
 * even pixel, 2 * round(v / 2), for yuv420p chroma alignment. 1280x720 gives 320,506,640x134.
 */
export function nextCardSvg(
  card: NextCard,
  now: number,
  size: OverlaySize,
): { svg: string; rect: PixelRect } {
  const scale = size.height / DESIGN_HEIGHT;
  const even = (value: number) => 2 * Math.round(value / 2);
  const rect: PixelRect = {
    x: even((size.width - CARD.width * scale) / 2),
    y: even(CARD.y * scale),
    width: even(CARD.width * scale),
    height: even(CARD.height * scale),
  };
  const designWidth = size.width / scale;
  const left = (designWidth - CARD.width) / 2;
  const centerX = designWidth / 2;
  const lines = cardLines(card, now);
  const inner = CARD.width - 96;
  const eyebrow = fitText(lines.eyebrow, 600, 34, inner, 22, 3);
  const title = fitText(lines.title, 700, 76, inner, 40);
  const centers = lines.detail
    ? [CARD.y + 44, CARD.y + 102, CARD.y + 164]
    : [CARD.y + 60, CARD.y + 126];
  const parts = [
    `<rect x="${left}" y="${CARD.y}" width="${CARD.width}" height="${CARD.height}" rx="24" fill="${INK}" fill-opacity="0.85"/>`,
    svgText(centerX, centers[0]!, eyebrow.text, {
      size: eyebrow.size,
      weight: 600,
      fill: card.kind === 'next' ? ACCENT : MUTED,
      anchor: 'middle',
      spacing: 3,
    }),
    svgText(centerX, centers[1]!, title.text, {
      size: title.size,
      weight: 700,
      fill: LIGHT,
      anchor: 'middle',
    }),
  ];
  if (lines.detail) {
    const detail = fitText(lines.detail, 600, 34, inner, 22, 1);
    parts.push(
      svgText(centerX, centers[2]!, detail.text, {
        size: detail.size,
        weight: 600,
        fill: MUTED,
        anchor: 'middle',
        spacing: 1,
      }),
    );
  }
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="${size.width}" height="${size.height}" ` +
    `viewBox="0 0 ${Math.round(designWidth * 100) / 100} ${DESIGN_HEIGHT}">${parts.join('')}</svg>`;
  return { svg, rect };
}
