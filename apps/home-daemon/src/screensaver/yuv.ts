/**
 * Opaque RGBA at the render size to a yuv420p frame at the output size
 * (BT.709, limited range), scaling each plane with a separable bilinear
 * filter in 8-bit fixed point.
 *
 * At 1080p the render size equals the chroma size, so chroma is copied and
 * only luma is scaled 2×. Sampling is center-aligned, so an exact 2× reduction
 * averages each 2×2 block.
 */
export type Size = { width: number; height: number };

/** Bytes in one yuv420p frame. */
export const yuv420pBytes = (size: Size) =>
  size.width * size.height + 2 * (size.width / 2) * (size.height / 2);

type Axis = { from: Int32Array; to: Int32Array; weight: Int32Array };

/** For each destination coordinate: the two source coordinates and the 0–256 weight of the second. */
function axis(source: number, destination: number): Axis {
  const from = new Int32Array(destination);
  const to = new Int32Array(destination);
  const weight = new Int32Array(destination);
  const ratio = source / destination;
  for (let index = 0; index < destination; index++) {
    const position = Math.min(source - 1, Math.max(0, (index + 0.5) * ratio - 0.5));
    const low = Math.floor(position);
    from[index] = low;
    to[index] = Math.min(source - 1, low + 1);
    weight[index] = Math.round((position - low) * 256);
  }
  return { from, to, weight };
}

/** Packed 32-bit stores below assume little-endian byte order (x86 and ARM both are). */
const LITTLE_ENDIAN = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1;

class PlaneScaler {
  private readonly columns: Axis;
  private readonly rows: Axis;
  /** One vertically blended source row, padded by one repeated sample at each end. */
  private readonly row: Uint16Array;
  private readonly identity: boolean;
  /** 2 or 4 for an exact upscale on both axes (packed fast paths), else 0. */
  private readonly factor: number;

  constructor(
    private readonly source: Size,
    private readonly destination: Size,
  ) {
    this.columns = axis(source.width, destination.width);
    this.rows = axis(source.height, destination.height);
    this.row = new Uint16Array(source.width + 2);
    this.identity = source.width === destination.width && source.height === destination.height;
    const factor = destination.width / source.width;
    this.factor =
      LITTLE_ENDIAN &&
      (factor === 2 || factor === 4) &&
      destination.height === source.height * factor &&
      source.width % 2 === 0
        ? factor
        : 0;
  }

  scale(plane: Uint8Array, out: Uint8Array, offset: number): void {
    const { width: sw } = this.source;
    const { width: dw, height: dh } = this.destination;
    if (this.identity) {
      out.set(plane, offset);
      return;
    }
    const packed =
      this.factor && (out.byteOffset + offset) % 4 === 0
        ? new Uint32Array(out.buffer, out.byteOffset + offset, (dw * dh) / 4)
        : undefined;
    const row = this.row;
    const { from: y0, to: y1, weight: wy } = this.rows;
    for (let y = 0; y < dh; y++) {
      const top = y0[y]! * sw;
      const bottom = y1[y]! * sw;
      const w = wy[y]!;
      const keep = 256 - w;
      // Vertical blend into 16-bit (value × 256), then horizontal blend with rounding.
      for (let x = 0; x < sw; x++) row[x + 1] = plane[top + x]! * keep + plane[bottom + x]! * w;
      row[0] = row[1]!;
      row[sw + 1] = row[sw]!;
      if (packed && this.factor === 2) this.double(packed, (y * dw) / 4);
      else if (packed) this.quadruple(packed, (y * dw) / 4);
      else this.general(out, offset + y * dw);
    }
  }

  /** 2×: each sample becomes ¾·itself + ¼·neighbor on each side; two samples per store. */
  private double(out: Uint32Array, at: number): void {
    const row = this.row;
    const sw = this.source.width;
    for (let x = 1; x <= sw; x += 2) {
      const a = row[x - 1]!;
      const b = row[x]!;
      const c = row[x + 1]!;
      const d = row[x + 2]!;
      out[at++] =
        ((a * 64 + b * 192 + 32768) >> 16) |
        (((b * 192 + c * 64 + 32768) >> 16) << 8) |
        (((b * 64 + c * 192 + 32768) >> 16) << 16) |
        (((c * 192 + d * 64 + 32768) >> 16) << 24);
    }
  }

  /** 4×: phases at −⅜, −⅛, +⅛, +⅜ of a sample; one sample per store. */
  private quadruple(out: Uint32Array, at: number): void {
    const row = this.row;
    const sw = this.source.width;
    for (let x = 1; x <= sw; x++) {
      const a = row[x - 1]!;
      const b = row[x]!;
      const c = row[x + 1]!;
      out[at++] =
        ((a * 96 + b * 160 + 32768) >> 16) |
        (((a * 32 + b * 224 + 32768) >> 16) << 8) |
        (((b * 224 + c * 32 + 32768) >> 16) << 16) |
        (((b * 160 + c * 96 + 32768) >> 16) << 24);
    }
  }

  private general(out: Uint8Array, at: number): void {
    const row = this.row;
    const { from: x0, to: x1, weight: wx } = this.columns;
    const dw = this.destination.width;
    for (let x = 0; x < dw; x++) {
      const right = wx[x]!;
      out[at++] = (row[x0[x]! + 1]! * (256 - right) + row[x1[x]! + 1]! * right + 32768) >> 16;
    }
  }
}

export class YuvConverter {
  private readonly y: Uint8Array;
  private readonly u: Uint8Array;
  private readonly v: Uint8Array;
  private readonly luma: PlaneScaler;
  private readonly chroma: PlaneScaler;
  readonly bytes: number;

  constructor(
    readonly source: Size,
    readonly output: Size,
  ) {
    if (output.width % 2 || output.height % 2) throw new RangeError('screensaver_yuv_size');
    const pixels = source.width * source.height;
    this.y = new Uint8Array(pixels);
    this.u = new Uint8Array(pixels);
    this.v = new Uint8Array(pixels);
    this.luma = new PlaneScaler(source, output);
    this.chroma = new PlaneScaler(source, { width: output.width / 2, height: output.height / 2 });
    this.bytes = yuv420pBytes(output);
  }

  /** Fills `out` (yuv420pBytes(output) bytes) from opaque RGBA at the source size. */
  convert(rgba: Uint8ClampedArray | Uint8Array, out: Uint8Array): void {
    if (out.length < this.bytes) throw new RangeError('screensaver_yuv_buffer');
    const { y, u, v } = this;
    for (let pixel = 0, at = 0; pixel < y.length; pixel++, at += 4) {
      const r = rgba[at]!;
      const g = rgba[at + 1]!;
      const b = rgba[at + 2]!;
      // BT.709 limited range, 8-bit fixed point (coefficients × 256).
      y[pixel] = (47 * r + 157 * g + 16 * b + 4096 + 128) >> 8;
      u[pixel] = (-26 * r - 86 * g + 112 * b + 32768 + 128) >> 8;
      v[pixel] = (112 * r - 102 * g - 10 * b + 32768 + 128) >> 8;
    }
    const lumaBytes = this.output.width * this.output.height;
    const chromaBytes = lumaBytes / 4;
    this.luma.scale(y, out, 0);
    this.chroma.scale(u, out, lumaBytes);
    this.chroma.scale(v, out, lumaBytes + chromaBytes);
  }
}
