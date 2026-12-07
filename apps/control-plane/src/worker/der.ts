/** A minimal DER reader: enough X.509 to check an App Attest certificate chain. Throws on
 * anything malformed. */
export type Tlv = { tag: number; value: Uint8Array; end: number };

export function readTlv(bytes: Uint8Array, at = 0): Tlv {
  if (at + 2 > bytes.length) throw new Error('der: truncated');
  const tag = bytes[at]!;
  let length = bytes[at + 1]!;
  let start = at + 2;
  if (length & 0x80) {
    const size = length & 0x7f;
    if (size === 0 || size > 3 || start + size > bytes.length) throw new Error('der: bad length');
    length = 0;
    for (let i = 0; i < size; i++) length = length * 256 + bytes[start + i]!;
    start += size;
  }
  const end = start + length;
  if (end > bytes.length) throw new Error('der: truncated');
  return { tag, value: bytes.subarray(start, end), end };
}

export function children(value: Uint8Array): Tlv[] {
  const out: Tlv[] = [];
  for (let at = 0; at < value.length;) {
    const tlv = readTlv(value, at);
    out.push(tlv);
    at = tlv.end;
  }
  return out;
}

const expect = (tlv: Tlv | undefined, tag: number): Tlv => {
  if (!tlv || tlv.tag !== tag) throw new Error(`der: expected tag ${tag}`);
  return tlv;
};

export function decodeOid(value: Uint8Array): string {
  if (value.length === 0) throw new Error('der: empty oid');
  const parts = [Math.floor(value[0]! / 40), value[0]! % 40];
  let n = 0;
  for (const byte of value.subarray(1)) {
    n = n * 128 + (byte & 0x7f);
    if (!(byte & 0x80)) {
      parts.push(n);
      n = 0;
    }
  }
  return parts.join('.');
}

function decodeTime(tlv: Tlv): number {
  const s = new TextDecoder().decode(tlv.value);
  const m =
    tlv.tag === 0x17
      ? /^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(s)
      : tlv.tag === 0x18
        ? /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(s)
        : null;
  if (!m) throw new Error('der: bad time');
  let year = Number(m[1]);
  if (tlv.tag === 0x17) year += year < 50 ? 2000 : 1900;
  return Date.UTC(year, Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6]));
}

export type Certificate = {
  /** The signed bytes (the whole TBSCertificate element). */
  tbs: Uint8Array;
  /** The signature algorithm OID, like 1.2.840.10045.4.3.2 (ecdsa-with-SHA256). */
  signatureAlgorithm: string;
  /** DER-encoded ECDSA signature. */
  signature: Uint8Array;
  /** The whole SubjectPublicKeyInfo element, ready for `crypto.subtle.importKey('spki')`. */
  spki: Uint8Array;
  /** The key's named curve OID. */
  curve: string;
  /** The public key as the BIT STRING holds it (an uncompressed EC point). */
  publicKey: Uint8Array;
  notBefore: number;
  notAfter: number;
  /** OID → extnValue contents. */
  extensions: Map<string, Uint8Array>;
};

export function parseCertificate(der: Uint8Array): Certificate {
  const cert = expect(readTlv(der), 0x30);
  if (cert.end !== der.length) throw new Error('der: trailing bytes');
  const parts = children(cert.value);
  const [tbsTlv, algorithm, signature] = parts;
  const fields = children(expect(tbsTlv, 0x30).value);
  const offset = fields[0]?.tag === 0xa0 ? 1 : 0; // explicit version
  const validity = children(expect(fields[offset + 3], 0x30).value);
  const [keyAlgorithm, keyBits] = children(expect(fields[offset + 5], 0x30).value);
  const [, curveOid] = children(expect(keyAlgorithm, 0x30).value);
  const extensions = new Map<string, Uint8Array>();
  const extField = fields.slice(offset + 6).find((f) => f.tag === 0xa3);
  if (extField)
    for (const ext of children(expect(children(extField.value)[0], 0x30).value)) {
      const items = children(expect(ext, 0x30).value);
      extensions.set(
        decodeOid(expect(items[0], 0x06).value),
        expect(items[items.length - 1], 0x04).value,
      );
    }
  return {
    tbs: elementBytes(cert.value, parts, 0),
    signatureAlgorithm: decodeOid(expect(children(expect(algorithm, 0x30).value)[0], 0x06).value),
    signature: expect(signature, 0x03).value.subarray(1),
    spki: elementBytes(tbsTlv!.value, fields, offset + 5),
    curve: decodeOid(expect(curveOid, 0x06).value),
    publicKey: expect(keyBits, 0x03).value.subarray(1),
    notBefore: decodeTime(validity[0]!),
    notAfter: decodeTime(validity[1]!),
    extensions,
  };
}

/** The full TLV bytes (header included) of `fields[index]` inside `parent`. */
function elementBytes(parent: Uint8Array, fields: Tlv[], index: number): Uint8Array {
  const start = index === 0 ? 0 : fields[index - 1]!.end;
  return parent.subarray(start, fields[index]!.end);
}
