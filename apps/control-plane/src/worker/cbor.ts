/** A minimal CBOR (RFC 8949) reader for App Attest attestation objects: definite lengths only.
 * Maps decode to `Map`, byte strings to `Uint8Array`. Throws on anything malformed. */
export function decodeCbor(bytes: Uint8Array): unknown {
  let at = 0;
  const take = (n: number) => {
    if (at + n > bytes.length) throw new Error('cbor: truncated');
    const out = bytes.subarray(at, at + n);
    at += n;
    return out;
  };
  const argument = (info: number): number => {
    if (info < 24) return info;
    const size = info === 24 ? 1 : info === 25 ? 2 : info === 26 ? 4 : info === 27 ? 8 : 0;
    if (!size) throw new Error('cbor: unsupported length');
    let n = 0;
    for (const byte of take(size)) n = n * 256 + byte;
    if (!Number.isSafeInteger(n)) throw new Error('cbor: length too large');
    return n;
  };
  const item = (depth: number): unknown => {
    if (depth > 16) throw new Error('cbor: too deep');
    const initial = take(1)[0]!;
    const major = initial >> 5;
    const info = initial & 0x1f;
    switch (major) {
      case 0:
        return argument(info);
      case 1:
        return -1 - argument(info);
      case 2:
        return take(argument(info)).slice();
      case 3:
        return new TextDecoder('utf-8', { fatal: true, ignoreBOM: false }).decode(
          take(argument(info)),
        );
      case 4: {
        const n = argument(info);
        const list: unknown[] = [];
        for (let i = 0; i < n; i++) list.push(item(depth + 1));
        return list;
      }
      case 5: {
        const n = argument(info);
        const map = new Map<unknown, unknown>();
        for (let i = 0; i < n; i++) map.set(item(depth + 1), item(depth + 1));
        return map;
      }
      case 7:
        if (info === 20) return false;
        if (info === 21) return true;
        if (info === 22) return null;
        throw new Error('cbor: unsupported simple value');
      default:
        throw new Error('cbor: unsupported type');
    }
  };
  const value = item(0);
  if (at !== bytes.length) throw new Error('cbor: trailing bytes');
  return value;
}
