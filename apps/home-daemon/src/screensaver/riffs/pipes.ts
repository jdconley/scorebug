import { Canvas } from '../canvas.js';
import { LIGHT, type Rgb } from '../color.js';
import { generator } from '../random.js';
import { inkBackdrop, smoothstep, type RiffContext, type RiffDefinition } from '../riff.js';

/**
 * Our riff on growing pipes: glossy tubes in the accent colors snake through a
 * 3D grid seen from above at an angle, one piece at a time, with ball joints
 * at every turn. When the grid is full it holds, fades, and starts again.
 *
 * Rendering is z-buffered per pixel (orthographic, analytic cylinder and
 * sphere normals). Finished pieces are drawn once into a cached layer; each
 * frame copies that layer and draws only the growing piece. The cache is
 * rebuilt from scratch if time goes backwards, so a frame depends only on
 * (seed, t).
 */
const GRID = { x: 16, y: 7, z: 10 };
const CELL = 92;
const RADIUS = 0.2;
const JOINT = 1.32;
const PIECES_PER_SECOND = 7.5;
const LAYOUT_PIECES = 520;
const HOLD = 3;
const FADE = 1.2;
const YAW = (38 * Math.PI) / 180;
const PITCH = (24 * Math.PI) / 180;
/** Light from the upper left, a little in front; Blinn half-vector toward the viewer. */
const LIGHT_DIRECTION = normalize([-0.45, 0.65, 0.62]);
const HALF = normalize([LIGHT_DIRECTION[0], LIGHT_DIRECTION[1], LIGHT_DIRECTION[2] + 1]);

type Vec = [number, number, number];
function normalize(v: Vec | readonly number[]): Vec {
  const length = Math.hypot(v[0]!, v[1]!, v[2]!) || 1;
  return [v[0]! / length, v[1]! / length, v[2]! / length];
}

type Node = { x: number; y: number; z: number };
export type Piece = {
  from: Node;
  to: Node;
  color: number;
  /** Ball joint at `from` (pipe start or a turn). */
  joint: boolean;
  /** Ball cap at `to` (pipe end). */
  cap: boolean;
};

const DIRECTIONS: Node[] = [
  { x: 1, y: 0, z: 0 },
  { x: -1, y: 0, z: 0 },
  { x: 0, y: 1, z: 0 },
  { x: 0, y: -1, z: 0 },
  { x: 0, y: 0, z: 1 },
  { x: 0, y: 0, z: -1 },
];

/** Every piece of one layout, in growth order: random walks that turn and never cross. */
export function layoutPipes(seed: number, layout: number, colors: number): Piece[] {
  const next = generator(seed, 0x919e, layout);
  const occupied = new Set<string>();
  const key = (node: Node) => `${node.x},${node.y},${node.z}`;
  const inside = (node: Node) =>
    node.x >= 0 &&
    node.y >= 0 &&
    node.z >= 0 &&
    node.x < GRID.x &&
    node.y < GRID.y &&
    node.z < GRID.z;
  const free = (node: Node) => inside(node) && !occupied.has(key(node));
  const step = (node: Node, direction: Node): Node => ({
    x: node.x + direction.x,
    y: node.y + direction.y,
    z: node.z + direction.z,
  });
  const pieces: Piece[] = [];
  let pipe = 0;
  while (pieces.length < LAYOUT_PIECES) {
    let start: Node | undefined;
    for (let attempt = 0; attempt < 60 && !start; attempt++) {
      const candidate = {
        x: Math.floor(next() * GRID.x),
        y: Math.floor(next() * GRID.y),
        z: Math.floor(next() * GRID.z),
      };
      if (free(candidate)) start = candidate;
    }
    if (!start) break;
    occupied.add(key(start));
    const color = (pipe + Math.floor(next() * 2)) % colors;
    pipe++;
    let node = start;
    let direction = DIRECTIONS[Math.floor(next() * DIRECTIONS.length)]!;
    let length = 0;
    let turned = true;
    const limit = 14 + Math.floor(next() * 40);
    while (length < limit && pieces.length < LAYOUT_PIECES) {
      let ahead = step(node, direction);
      let turning = false;
      if (!free(ahead) || (length > 0 && next() < 0.24)) {
        const options = DIRECTIONS.filter(
          (option) =>
            free(step(node, option)) &&
            !(
              option.x === -direction.x &&
              option.y === -direction.y &&
              option.z === -direction.z
            ) &&
            !(option.x === direction.x && option.y === direction.y && option.z === direction.z),
        );
        if (!options.length) {
          if (!free(ahead)) break;
        } else {
          direction = options[Math.floor(next() * options.length)]!;
          ahead = step(node, direction);
          turning = true;
        }
      }
      occupied.add(key(ahead));
      pieces.push({ from: node, to: ahead, color, joint: turned || turning, cap: false });
      turned = false;
      node = ahead;
      length++;
    }
    if (length > 0) pieces.at(-1)!.cap = true;
  }
  return pieces;
}

export const pipes: RiffDefinition = {
  name: 'pipes',
  create(context: RiffContext) {
    const { width, height, scale, seed } = context;
    const background = inkBackdrop(context);
    const colors: Rgb[] = [...context.palette, LIGHT];
    const cellPx = CELL * scale;
    const radius = RADIUS * cellPx;
    const cosYaw = Math.cos(YAW);
    const sinYaw = Math.sin(YAW);
    const cosPitch = Math.cos(PITCH);
    const sinPitch = Math.sin(PITCH);
    /** Grid node to (screen x, screen y, depth toward the viewer) in pixels. */
    const project = (node: Node): Vec => {
      const x = (node.x - (GRID.x - 1) / 2) * cellPx;
      const y = (node.y - (GRID.y - 1) / 2) * cellPx;
      const z = (node.z - (GRID.z - 1) / 2) * cellPx;
      const x1 = x * cosYaw - z * sinYaw;
      const z1 = x * sinYaw + z * cosYaw;
      const y2 = y * cosPitch - z1 * sinPitch;
      const z2 = y * sinPitch + z1 * cosPitch;
      return [width / 2 + x1, height / 2 - y2, z2];
    };

    const layer = new Canvas(width, height);
    const depth = new Float32Array(width * height);
    let layout = -1;
    let drawn = 0;
    let pieces: Piece[] = [];
    const cycle = LAYOUT_PIECES / PIECES_PER_SECOND + HOLD + FADE;

    const shade = (color: Rgb, nx: number, ny: number, nz: number): Rgb => {
      const diffuse = Math.max(
        0,
        nx * LIGHT_DIRECTION[0] + ny * LIGHT_DIRECTION[1] + nz * LIGHT_DIRECTION[2],
      );
      const facing = Math.max(0, nx * HALF[0] + ny * HALF[1] + nz * HALF[2]);
      const specular = facing ** 36 * 0.85;
      const rim = (1 - nz) ** 3 * 0.12;
      const light = 0.16 + 0.92 * diffuse;
      return [
        color[0] * light + 255 * (specular + rim),
        color[1] * light + 255 * (specular + rim),
        color[2] * light + 255 * (specular + rim),
      ];
    };

    /** Writes a shaded, depth-tested pixel; `write` also stores its depth. */
    const plot = (
      target: Canvas,
      index: number,
      rgb: Rgb,
      coverage: number,
      z: number,
      write: boolean,
    ) => {
      if (z <= depth[index]!) return;
      const data = target.data;
      const at = index * 4;
      data[at] = data[at]! + (rgb[0] - data[at]!) * coverage;
      data[at + 1] = data[at + 1]! + (rgb[1] - data[at + 1]!) * coverage;
      data[at + 2] = data[at + 2]! + (rgb[2] - data[at + 2]!) * coverage;
      if (write && coverage >= 0.5) depth[index] = z;
    };

    function sphere(target: Canvas, center: Vec, r: number, color: Rgb, write: boolean) {
      const [cx, cy, cz] = center;
      target.spans(cx, cy, cx, cy, r + 1, (y, left, right) => {
        const dy = cy - (y + 0.5);
        for (let x = left; x <= right; x++) {
          const dx = x + 0.5 - cx;
          const distance = Math.sqrt(dx * dx + dy * dy);
          const coverage = Math.min(1, r - distance + 0.5);
          if (coverage <= 0) continue;
          const nx = dx / r;
          const ny = dy / r;
          const nz = Math.sqrt(Math.max(0, 1 - nx * nx - ny * ny));
          plot(target, y * width + x, shade(color, nx, ny, nz), coverage, cz + nz * r, write);
        }
      });
    }

    function tube(target: Canvas, a: Vec, b: Vec, color: Rgb, write: boolean) {
      const dx = b[0] - a[0];
      const dy = b[1] - a[1];
      const dz = b[2] - a[2];
      const lengthSquared = dx * dx + dy * dy;
      // A piece that has only just started growing has no visible length yet.
      if (lengthSquared < 0.25) return;
      // View space has y up; screen y grows down.
      const axis = normalize([dx, -dy, dz]);
      const perpendicular = normalize([axis[1], -axis[0], 0]);
      const toward = normalize([-axis[2] * axis[0], -axis[2] * axis[1], 1 - axis[2] * axis[2]]);
      target.spans(a[0], a[1], b[0], b[1], radius + 1, (y, left, right) => {
        const py = y + 0.5 - a[1];
        for (let x = left; x <= right; x++) {
          const px = x + 0.5 - a[0];
          const t = (px * dx + py * dy) / lengthSquared;
          if (t < 0 || t > 1) continue;
          const ox = px - t * dx;
          const oy = -(py - t * dy);
          const offset = ox * perpendicular[0] + oy * perpendicular[1];
          const coverage = Math.min(1, radius - Math.abs(offset) + 0.5);
          if (coverage <= 0) continue;
          const s = Math.max(-1, Math.min(1, offset / radius));
          const c = Math.sqrt(1 - s * s);
          const nx = s * perpendicular[0] + c * toward[0];
          const ny = s * perpendicular[1] + c * toward[1];
          const nz = s * perpendicular[2] + c * toward[2];
          const z = a[2] + t * dz + c * radius * toward[2];
          plot(target, y * width + x, shade(color, nx, ny, nz), coverage, z, write);
        }
      });
    }

    function drawPiece(target: Canvas, piece: Piece, progress: number, write: boolean) {
      const from = project(piece.from);
      const end = project(piece.to);
      const to: Vec = [
        from[0] + (end[0] - from[0]) * progress,
        from[1] + (end[1] - from[1]) * progress,
        from[2] + (end[2] - from[2]) * progress,
      ];
      const color = colors[piece.color % colors.length]!;
      tube(target, from, to, color, write);
      if (piece.joint) sphere(target, from, radius * JOINT, color, write);
      if (piece.cap && progress >= 1) sphere(target, end, radius * JOINT, color, write);
    }

    function reset(next: number) {
      layout = next;
      pieces = layoutPipes(seed, layout, colors.length);
      layer.copyFrom(background);
      depth.fill(-Infinity);
      drawn = 0;
    }

    return {
      draw(canvas, t) {
        const current = Math.floor(Math.max(0, t) / cycle);
        const local = Math.max(0, t) - current * cycle;
        if (current !== layout) reset(current);
        const complete = Math.min(pieces.length, Math.floor(local * PIECES_PER_SECOND));
        if (complete < drawn) reset(current);
        for (; drawn < complete; drawn++) drawPiece(layer, pieces[drawn]!, 1, true);
        canvas.copyFrom(layer);
        if (drawn < pieces.length)
          drawPiece(canvas, pieces[drawn]!, local * PIECES_PER_SECOND - drawn, false);
        const fade = smoothstep((local - (cycle - FADE)) / FADE);
        if (fade > 0) canvas.crossfade(background, fade);
      },
    };
  },
};
