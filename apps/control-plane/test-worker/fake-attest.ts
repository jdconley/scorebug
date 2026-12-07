// A stand-in for Apple's App Attest service: a test root and intermediate CA, and attestation
// objects built the way a device builds them (Apple's "Validating apps that connect to your
// server"), so the Worker's real verifier runs against them.

const text = new TextEncoder();
const concat = (parts: Uint8Array[]) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
};
export const sha256 = async (...parts: Uint8Array[]) =>
  new Uint8Array(await crypto.subtle.digest('SHA-256', concat(parts)));
export const base64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));

// ------------------------------------------------------------------ DER writer

const length = (n: number) => (n < 0x80 ? [n] : n < 0x100 ? [0x81, n] : [0x82, n >> 8, n & 0xff]);
const tlv = (tag: number, ...parts: Uint8Array[]) => {
  const body = concat(parts);
  return concat([Uint8Array.of(tag, ...length(body.length)), body]);
};
const seq = (...parts: Uint8Array[]) => tlv(0x30, ...parts);
const set = (...parts: Uint8Array[]) => tlv(0x31, ...parts);
const explicit = (n: number, ...parts: Uint8Array[]) => tlv(0xa0 + n, ...parts);
const octets = (bytes: Uint8Array) => tlv(0x04, bytes);
const bits = (bytes: Uint8Array) => tlv(0x03, Uint8Array.of(0), bytes);
const integer = (bytes: Uint8Array) => {
  let start = 0;
  while (start < bytes.length - 1 && bytes[start] === 0) start++;
  const trimmed = bytes.subarray(start);
  return tlv(0x02, trimmed[0]! & 0x80 ? concat([Uint8Array.of(0), trimmed]) : trimmed);
};
const oid = (dotted: string) => {
  const [a, b, ...rest] = dotted.split('.').map(Number);
  const out = [a! * 40 + b!];
  for (const n of rest) {
    const chunk = [n & 0x7f];
    for (let v = n >>> 7; v > 0; v >>>= 7) chunk.unshift((v & 0x7f) | 0x80);
    out.push(...chunk);
  }
  return tlv(0x06, Uint8Array.from(out));
};
const time = (ms: number) => {
  const iso = new Date(ms).toISOString(); // 2026-12-06T20:00:00.000Z
  const digits = iso.slice(0, 19).replace(/[-T:]/g, '');
  return tlv(0x17, text.encode(digits.slice(2) + 'Z'));
};
const name = (cn: string) => seq(set(seq(oid('2.5.4.3'), tlv(0x0c, text.encode(cn)))));

type Curve = 'P-256' | 'P-384';
const SIG_OID = { 'P-256': '1.2.840.10045.4.3.2', 'P-384': '1.2.840.10045.4.3.3' };
const HASH = { 'P-256': 'SHA-256', 'P-384': 'SHA-384' };

type Signer = { key: CryptoKeyPair; curve: Curve; cn: string };
const newKey = (curve: Curve) =>
  crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: curve }, true, [
    'sign',
    'verify',
  ]) as Promise<CryptoKeyPair>;
const spki = async (key: CryptoKeyPair) =>
  new Uint8Array((await crypto.subtle.exportKey('spki', key.publicKey)) as ArrayBuffer);

async function certificate(p: {
  subject: string;
  subjectKey: CryptoKeyPair;
  issuer: Signer;
  notBefore: number;
  notAfter: number;
  extensions?: Uint8Array[];
}): Promise<Uint8Array> {
  const algorithm = seq(oid(SIG_OID[p.issuer.curve]));
  const tbs = seq(
    explicit(0, integer(Uint8Array.of(2))),
    integer(crypto.getRandomValues(new Uint8Array(8))),
    algorithm,
    name(p.issuer.cn),
    seq(time(p.notBefore), time(p.notAfter)),
    name(p.subject),
    await spki(p.subjectKey),
    ...(p.extensions ? [explicit(3, seq(...p.extensions))] : []),
  );
  const raw = new Uint8Array(
    await crypto.subtle.sign(
      { name: 'ECDSA', hash: HASH[p.issuer.curve] },
      p.issuer.key.privateKey,
      tbs,
    ),
  );
  const half = raw.length / 2;
  const signature = seq(integer(raw.subarray(0, half)), integer(raw.subarray(half)));
  return seq(tbs, algorithm, bits(signature));
}

// ------------------------------------------------------------------ CBOR writer

type Cbor = string | number | Uint8Array | Cbor[] | Map<string, Cbor>;
const head = (major: number, n: number) =>
  n < 24
    ? Uint8Array.of((major << 5) | n)
    : n < 0x100
      ? Uint8Array.of((major << 5) | 24, n)
      : Uint8Array.of((major << 5) | 25, n >> 8, n & 0xff);
export function cbor(value: Cbor): Uint8Array {
  if (typeof value === 'number') return head(0, value);
  if (typeof value === 'string') {
    const bytes = text.encode(value);
    return concat([head(3, bytes.length), bytes]);
  }
  if (value instanceof Uint8Array) return concat([head(2, value.length), value]);
  if (Array.isArray(value)) return concat([head(4, value.length), ...value.map(cbor)]);
  return concat([head(5, value.size), ...[...value].flatMap(([k, v]) => [cbor(k), cbor(v)])]);
}

// ------------------------------------------------------------- the stand-in CA

const DAY = 24 * 60 * 60 * 1000;
export const PRODUCTION_AAGUID = concat([text.encode('appattest'), new Uint8Array(7)]);
export const DEVELOPMENT_AAGUID = text.encode('appattestdevelop');

export type AttestOptions = {
  appId: string;
  clientDataHash: Uint8Array;
  aaguid?: Uint8Array;
  counter?: number;
  /** Signs the nonce extension over this hash instead of the right one. */
  wrongNonce?: boolean;
  /** Puts another key's ID in authData and keyId. */
  otherKeyId?: boolean;
  leafNotAfter?: number;
};

export async function testAttestationCA(now = Date.now()) {
  const rootKey = await newKey('P-384');
  const root: Signer = { key: rootKey, curve: 'P-384', cn: 'Test App Attestation Root CA' };
  const rootDer = await certificate({
    subject: root.cn,
    subjectKey: rootKey,
    issuer: root,
    notBefore: now - DAY,
    notAfter: now + 3650 * DAY,
  });
  const intermediateKey = await newKey('P-384');
  const intermediate: Signer = {
    key: intermediateKey,
    curve: 'P-384',
    cn: 'Test App Attestation CA 1',
  };
  const intermediateDer = await certificate({
    subject: intermediate.cn,
    subjectKey: intermediateKey,
    issuer: root,
    notBefore: now - DAY,
    notAfter: now + 365 * DAY,
  });
  const rootPem = `-----BEGIN CERTIFICATE-----\n${base64(rootDer)}\n-----END CERTIFICATE-----\n`;

  async function attest(o: AttestOptions) {
    const leafKey = await newKey('P-256');
    const point = (await spki(leafKey)).subarray(-65);
    const keyId = o.otherKeyId ? await sha256(text.encode('another key')) : await sha256(point);
    const authData = concat([
      await sha256(text.encode(o.appId)),
      Uint8Array.of(0x40),
      Uint8Array.of(0, 0, 0, o.counter ?? 0),
      o.aaguid ?? PRODUCTION_AAGUID,
      Uint8Array.of(0, keyId.length),
      keyId,
      Uint8Array.of(0xa0), // the COSE key, unused by the verifier
    ]);
    const nonce = o.wrongNonce
      ? await sha256(authData, new Uint8Array(32))
      : await sha256(authData, o.clientDataHash);
    const leafDer = await certificate({
      subject: 'leaf',
      subjectKey: leafKey,
      issuer: intermediate,
      notBefore: now - DAY,
      notAfter: o.leafNotAfter ?? now + 30 * DAY,
      extensions: [seq(oid('1.2.840.113635.100.8.2'), octets(seq(explicit(1, octets(nonce)))))],
    });
    const attestation = cbor(
      new Map<string, Cbor>([
        ['fmt', 'apple-appattest'],
        [
          'attStmt',
          new Map<string, Cbor>([
            ['x5c', [leafDer, intermediateDer]],
            ['receipt', new Uint8Array(4)],
          ]),
        ],
        ['authData', authData],
      ]),
    );
    return { keyId: base64(keyId), attestation };
  }

  return { rootPem, attest };
}
