import { decodeCbor } from './cbor.js';
import { children, parseCertificate, readTlv, type Certificate } from './der.js';

/**
 * Apple's App Attestation root (https://www.apple.com/certificateauthority/), valid to 2045.
 * SHA-256 fingerprint 1C:B9:82:3B:A2:8B:A6:AD:2D:33:A0:06:94:1D:E2:AE:4F:51:3E:F1:D4:E8:31:B9:F7:E0:FA:7B:62:42:C9:32.
 */
export const APPLE_APP_ATTEST_ROOT = `-----BEGIN CERTIFICATE-----
MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw
JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK
QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa
Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv
biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y
bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh
NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au
Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/
MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw
CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn
53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV
oyFraWVIyd/dganmrduC1bmTBGwD
-----END CERTIFICATE-----`;

export class AttestationError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

/** Checks a device's App Attest attestation before the server trusts its key. */
export interface DeviceAttestation {
  verify(p: {
    /** base64, as `DCAppAttestService.generateKey` returns it. */
    keyId: string;
    attestation: Uint8Array;
    /** SHA-256 of the server's one-time challenge. */
    clientDataHash: Uint8Array;
    now: number;
  }): Promise<void>;
}

const NONCE_EXTENSION = '1.2.840.113635.100.8.2';
const CURVES: Record<string, { name: string; size: number }> = {
  '1.2.840.10045.3.1.7': { name: 'P-256', size: 32 },
  '1.3.132.0.34': { name: 'P-384', size: 48 },
};
const HASHES: Record<string, string> = {
  '1.2.840.10045.4.3.2': 'SHA-256',
  '1.2.840.10045.4.3.3': 'SHA-384',
};
const text = new TextEncoder();
const AAGUIDS = [
  'appattest\0\0\0\0\0\0\0', // production
  'appattestdevelop',
].map((s) => text.encode(s));

export function pemToDer(pem: string): Uint8Array {
  const body = pem.replace(/-----(BEGIN|END) CERTIFICATE-----/g, '').replace(/\s+/g, '');
  return Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
}

const equal = (a: Uint8Array, b: Uint8Array) =>
  a.length === b.length && a.every((byte, i) => byte === b[i]);
const sha256 = async (...parts: Uint8Array[]) => {
  const all = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const part of parts) {
    all.set(part, at);
    at += part.length;
  }
  return new Uint8Array(await crypto.subtle.digest('SHA-256', all));
};

/** DER ECDSA-Sig-Value → the raw r‖s WebCrypto verifies. */
function rawSignature(der: Uint8Array, size: number): Uint8Array {
  const [r, s] = children(readTlv(der).value);
  const out = new Uint8Array(size * 2);
  for (const [i, part] of [r!, s!].entries()) {
    let value = part.value;
    while (value.length > size && value[0] === 0) value = value.subarray(1);
    if (value.length > size) throw new Error('signature too long');
    out.set(value, i * size + (size - value.length));
  }
  return out;
}

/** Whether `issuer`'s key signed `cert`, and `cert` is valid at `now`. */
async function signedBy(cert: Certificate, issuer: Certificate, now: number): Promise<boolean> {
  if (now < cert.notBefore || now > cert.notAfter) return false;
  const curve = CURVES[issuer.curve];
  const hash = HASHES[cert.signatureAlgorithm];
  if (!curve || !hash) return false;
  const key = await crypto.subtle.importKey(
    'spki',
    issuer.spki,
    { name: 'ECDSA', namedCurve: curve.name },
    false,
    ['verify'],
  );
  return crypto.subtle.verify(
    { name: 'ECDSA', hash },
    key,
    rawSignature(cert.signature, curve.size),
    cert.tbs,
  );
}

/** The nonce Apple certified: SEQUENCE { [1] EXPLICIT OCTET STRING }. */
function certifiedNonce(extension: Uint8Array | undefined): Uint8Array | null {
  if (!extension) return null;
  const tagged = children(readTlv(extension).value).find((t) => t.tag === 0xa1);
  const octets = tagged ? readTlv(tagged.value) : null;
  return octets?.tag === 0x04 ? octets.value : null;
}

/**
 * Apple's App Attest server-side checks ("Validating apps that connect to your server"):
 * the certificate chain to Apple's root, the nonce over authData and the challenge, the key ID,
 * the app ID, a zero counter and a known environment.
 */
export function appleAttestation(
  appId: string,
  rootPem = APPLE_APP_ATTEST_ROOT,
): DeviceAttestation {
  const root = parseCertificate(pemToDer(rootPem));
  return {
    async verify({ keyId, attestation, clientDataHash, now }) {
      let leaf: Certificate,
        intermediate: Certificate,
        authData: Uint8Array,
        keyIdBytes: Uint8Array;
      try {
        const object = decodeCbor(attestation);
        if (!(object instanceof Map) || object.get('fmt') !== 'apple-appattest') throw new Error();
        const statement = object.get('attStmt');
        const x5c = statement instanceof Map ? statement.get('x5c') : null;
        const data = object.get('authData');
        if (!Array.isArray(x5c) || x5c.length < 2 || !(data instanceof Uint8Array))
          throw new Error();
        if (!x5c.every((c) => c instanceof Uint8Array)) throw new Error();
        leaf = parseCertificate(x5c[0] as Uint8Array);
        intermediate = parseCertificate(x5c[1] as Uint8Array);
        authData = data;
        keyIdBytes = Uint8Array.from(atob(keyId), (c) => c.charCodeAt(0));
        if (authData.length < 55) throw new Error();
      } catch {
        throw new AttestationError('format');
      }
      let chained = false;
      try {
        chained =
          now >= root.notBefore &&
          now <= root.notAfter &&
          (await signedBy(intermediate, root, now)) &&
          (await signedBy(leaf, intermediate, now));
      } catch {
        chained = false;
      }
      if (!chained) throw new AttestationError('chain');
      const nonce = certifiedNonce(leaf.extensions.get(NONCE_EXTENSION));
      if (!nonce || !equal(nonce, await sha256(authData, clientDataHash)))
        throw new AttestationError('nonce');
      if (!equal(await sha256(leaf.publicKey), keyIdBytes)) throw new AttestationError('key_id');
      if (!equal(authData.subarray(0, 32), await sha256(text.encode(appId))))
        throw new AttestationError('rp_id');
      const view = new DataView(authData.buffer, authData.byteOffset, authData.byteLength);
      if (view.getUint32(33) !== 0) throw new AttestationError('counter');
      const aaguid = authData.subarray(37, 53);
      if (!AAGUIDS.some((known) => equal(known, aaguid))) throw new AttestationError('aaguid');
      const idLength = view.getUint16(53);
      if (!equal(authData.subarray(55, 55 + idLength), keyIdBytes))
        throw new AttestationError('key_id');
    },
  };
}
