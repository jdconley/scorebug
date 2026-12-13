// Stand-in for Apple's StoreKit 2 / App Store Server Notifications v2 JWS signer:
// a real P-384 test root and intermediate CA with ES256/ES384 leaf certificates so the
// Worker's real `appleStoreKitVerifier` runs full X.509 + WebCrypto JWS checks against it.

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
const base64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
const b64url = (bytes: Uint8Array) =>
  base64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

// ------------------------------------------------------------------ DER writer

const length = (n: number) => (n < 0x80 ? [n] : n < 0x100 ? [0x81, n] : [0x82, n >> 8, n & 0xff]);
const tlv = (tag: number, ...parts: Uint8Array[]) => {
  const body = concat(parts);
  return concat([Uint8Array.of(tag, ...length(body.length)), body]);
};
const seq = (...parts: Uint8Array[]) => tlv(0x30, ...parts);
const set = (...parts: Uint8Array[]) => tlv(0x31, ...parts);
const explicit = (n: number, ...parts: Uint8Array[]) => tlv(0xa0 + n, ...parts);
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
  const iso = new Date(ms).toISOString();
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

const DAY = 24 * 60 * 60 * 1000;

export type SignJwsOptions = {
  alg?: 'ES256' | 'ES384';
  leafNotAfter?: number;
  tamperSignature?: boolean;
};

export async function testStoreKitCA(now = Date.now()) {
  const rootKey = await newKey('P-384');
  const root: Signer = { key: rootKey, curve: 'P-384', cn: 'Test Apple Root CA - G3' };
  const rootDer = await certificate({
    subject: root.cn,
    subjectKey: rootKey,
    issuer: root,
    notBefore: now - 365 * DAY,
    notAfter: now + 3650 * DAY,
  });

  const intermediateKey = await newKey('P-384');
  const intermediate: Signer = {
    key: intermediateKey,
    curve: 'P-384',
    cn: 'Test Apple Worldwide Developer Relations CA',
  };
  const intermediateDer = await certificate({
    subject: intermediate.cn,
    subjectKey: intermediateKey,
    issuer: root,
    notBefore: now - 365 * DAY,
    notAfter: now + 3650 * DAY,
  });

  const leaf256Key = await newKey('P-256');
  const leaf256Der = await certificate({
    subject: 'Test App Store Signer ES256',
    subjectKey: leaf256Key,
    issuer: intermediate,
    notBefore: now - 365 * DAY,
    notAfter: now + 3650 * DAY,
  });

  const leaf384Key = await newKey('P-384');
  const leaf384Der = await certificate({
    subject: 'Test App Store Signer ES384',
    subjectKey: leaf384Key,
    issuer: intermediate,
    notBefore: now - 365 * DAY,
    notAfter: now + 3650 * DAY,
  });

  const rootPem = `-----BEGIN CERTIFICATE-----\n${base64(rootDer)}\n-----END CERTIFICATE-----\n`;

  async function signJws(
    payload: Record<string, unknown>,
    opts: SignJwsOptions = {},
  ): Promise<string> {
    const alg = opts.alg ?? 'ES256';
    const curve: Curve = alg === 'ES384' ? 'P-384' : 'P-256';
    let leafKey = alg === 'ES384' ? leaf384Key : leaf256Key;
    let leafDer = alg === 'ES384' ? leaf384Der : leaf256Der;
    if (opts.leafNotAfter !== undefined) {
      leafKey = await newKey(curve);
      leafDer = await certificate({
        subject: 'Custom Leaf',
        subjectKey: leafKey,
        issuer: intermediate,
        notBefore: Math.min(now - DAY, opts.leafNotAfter - DAY),
        notAfter: opts.leafNotAfter,
      });
    }
    const header = {
      alg,
      x5c: [base64(leafDer), base64(intermediateDer), base64(rootDer)],
    };
    const headerB64 = b64url(text.encode(JSON.stringify(header)));
    const payloadB64 = b64url(text.encode(JSON.stringify(payload)));
    const signingInput = text.encode(`${headerB64}.${payloadB64}`);
    const sig = new Uint8Array(
      await crypto.subtle.sign(
        { name: 'ECDSA', hash: HASH[curve] },
        leafKey.privateKey,
        signingInput,
      ),
    );
    if (opts.tamperSignature) sig[0] = (sig[0]! ^ 0xff) & 0xff;
    return `${headerB64}.${payloadB64}.${b64url(sig)}`;
  }

  async function signTransaction(
    fields: Record<string, unknown>,
    opts: SignJwsOptions = {},
  ): Promise<string> {
    return signJws(
      {
        transactionId: 'tx-1',
        originalTransactionId: 'orig-1',
        bundleId: 'live.scorebug.app',
        productId: 'live.scorebug.app.team.hd.monthly',
        environment: 'Sandbox',
        purchaseDate: now - 1000,
        expiresDate: now + 30 * DAY,
        signedDate: now,
        ...fields,
      },
      opts,
    );
  }

  async function signNotification(
    fields: {
      notificationType: string;
      subtype?: string;
      bundleId?: string;
      environment?: string;
      transaction?: Record<string, unknown>;
      renewalInfo?: Record<string, unknown>;
    },
    opts: SignJwsOptions = {},
  ): Promise<string> {
    const data: Record<string, unknown> = {
      bundleId: fields.bundleId ?? 'live.scorebug.app',
      environment: fields.environment ?? 'Sandbox',
    };
    if (fields.transaction)
      data.signedTransactionInfo = await signTransaction(fields.transaction, opts);
    if (fields.renewalInfo) data.signedRenewalInfo = await signJws(fields.renewalInfo, opts);
    return signJws(
      {
        notificationType: fields.notificationType,
        ...(fields.subtype ? { subtype: fields.subtype } : {}),
        notificationUUID: crypto.randomUUID(),
        version: '2.0',
        signedDate: now,
        data,
      },
      opts,
    );
  }

  return { rootPem, signJws, signTransaction, signNotification };
}
