import { pemToDer } from './app-attest.js';
import { children, parseCertificate, readTlv, type Certificate } from './der.js';

/**
 * Apple Root CA - G3 (https://www.apple.com/certificateauthority/), valid 2014-04-30 to 2039-04-30.
 * SHA-256 fingerprint 63:34:3A:BF:B8:9A:6A:03:EB:B5:7E:9B:3F:5F:A7:BE:7C:4F:5C:75:6F:30:17:B3:A8:C4:88:C3:65:3E:91:79.
 */
export const APPLE_ROOT_CA_G3 = `-----BEGIN CERTIFICATE-----
MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwS
QXBwbGUgUm9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9u
IEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcN
MTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBS
b290IENBIC0gRzMxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0aG9y
aXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49
AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtf
TjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dvMVztK517
IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr
MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gA
MGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4
at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM
6BgD56KyKA==
-----END CERTIFICATE-----`;

export type StoreKitEnvironment = 'Production' | 'Sandbox';

export type StoreKitTransaction = {
  transactionId: string;
  originalTransactionId: string;
  bundleId: string;
  productId: string;
  environment: StoreKitEnvironment;
  purchaseDate: number;
  expiresDate?: number;
  revocationDate?: number;
  revocationReason?: number;
  appAccountToken?: string;
  signedDate?: number;
};

export type StoreKitRenewalInfo = {
  originalTransactionId: string;
  autoRenewProductId?: string;
  productId?: string;
  autoRenewStatus?: 0 | 1;
  gracePeriodExpiresDate?: number;
  isInBillingRetryPeriod?: boolean;
  expirationIntent?: number;
  environment?: StoreKitEnvironment;
};

export type StoreKitNotification = {
  notificationType: string;
  subtype?: string;
  notificationUUID?: string;
  environment?: StoreKitEnvironment;
  transaction?: StoreKitTransaction;
  renewalInfo?: StoreKitRenewalInfo;
};

export class StoreKitError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

/** Verifies StoreKit 2 signed transactions and App Store Server Notifications v2 JWS payloads. */
export interface StoreKitVerifier {
  verifyTransaction(signedTransaction: string, now: number): Promise<StoreKitTransaction>;
  verifyNotification(signedPayload: string, now: number): Promise<StoreKitNotification>;
}

const CURVES: Record<string, { name: string; size: number }> = {
  '1.2.840.10045.3.1.7': { name: 'P-256', size: 32 },
  '1.3.132.0.34': { name: 'P-384', size: 48 },
};
const CERT_HASHES: Record<string, string> = {
  '1.2.840.10045.4.3.2': 'SHA-256',
  '1.2.840.10045.4.3.3': 'SHA-384',
};
const JWS_ALGS: Record<
  string,
  { curveOid: string; namedCurve: string; hash: string; size: number }
> = {
  ES256: { curveOid: '1.2.840.10045.3.1.7', namedCurve: 'P-256', hash: 'SHA-256', size: 32 },
  ES384: { curveOid: '1.3.132.0.34', namedCurve: 'P-384', hash: 'SHA-384', size: 48 },
};

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

const equal = (a: Uint8Array, b: Uint8Array) =>
  a.length === b.length && a.every((byte, i) => byte === b[i]);

function b64Decode(b64: string): Uint8Array {
  const clean = b64.replace(/\s+/g, '');
  return Uint8Array.from(atob(clean), (c) => c.charCodeAt(0));
}

function b64urlDecode(input: string): Uint8Array {
  if (!/^[A-Za-z0-9_-]+$/.test(input)) throw new StoreKitError('format');
  const padded =
    input.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (input.length % 4)) % 4);
  return Uint8Array.from(atob(padded), (c) => c.charCodeAt(0));
}

/** DER ECDSA-Sig-Value -> raw r||s for WebCrypto verify. */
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
  const hash = CERT_HASHES[cert.signatureAlgorithm];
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

async function verifyJws(
  jws: string,
  root: Certificate,
  rootDer: Uint8Array,
  now: number,
): Promise<Record<string, unknown>> {
  const parts = jws.split('.');
  if (parts.length !== 3 || parts.some((p) => !p)) throw new StoreKitError('format');
  const [headerB64, payloadB64, sigB64] = parts as [string, string, string];

  let header: { alg?: unknown; x5c?: unknown };
  let payload: unknown;
  let sigBytes: Uint8Array;
  try {
    header = JSON.parse(textDecoder.decode(b64urlDecode(headerB64))) as {
      alg?: unknown;
      x5c?: unknown;
    };
    payload = JSON.parse(textDecoder.decode(b64urlDecode(payloadB64)));
    sigBytes = b64urlDecode(sigB64);
  } catch {
    throw new StoreKitError('format');
  }
  if (!payload || typeof payload !== 'object' || Array.isArray(payload))
    throw new StoreKitError('format');

  const alg = typeof header.alg === 'string' ? JWS_ALGS[header.alg] : undefined;
  if (!alg) throw new StoreKitError('alg');

  const x5c = header.x5c;
  if (!Array.isArray(x5c) || x5c.length !== 3 || !x5c.every((c) => typeof c === 'string'))
    throw new StoreKitError('chain');

  let leaf: Certificate;
  let intermediate: Certificate;
  let certRootDer: Uint8Array;
  try {
    leaf = parseCertificate(b64Decode(x5c[0] as string));
    intermediate = parseCertificate(b64Decode(x5c[1] as string));
    certRootDer = b64Decode(x5c[2] as string);
  } catch {
    throw new StoreKitError('chain');
  }

  if (!equal(certRootDer, rootDer)) throw new StoreKitError('chain');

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
  if (!chained) throw new StoreKitError('chain');

  if (leaf.curve !== alg.curveOid || sigBytes.length !== alg.size * 2)
    throw new StoreKitError('signature');

  let valid = false;
  try {
    const key = await crypto.subtle.importKey(
      'spki',
      leaf.spki,
      { name: 'ECDSA', namedCurve: alg.namedCurve },
      false,
      ['verify'],
    );
    valid = await crypto.subtle.verify(
      { name: 'ECDSA', hash: alg.hash },
      key,
      sigBytes,
      textEncoder.encode(`${headerB64}.${payloadB64}`),
    );
  } catch {
    valid = false;
  }
  if (!valid) throw new StoreKitError('signature');

  return payload as Record<string, unknown>;
}

const isEnvironment = (v: unknown): v is StoreKitEnvironment =>
  v === 'Production' || v === 'Sandbox';

function parseTransactionPayload(
  raw: Record<string, unknown>,
  expectedBundleId: string,
): StoreKitTransaction {
  const {
    transactionId,
    originalTransactionId,
    bundleId,
    productId,
    environment,
    purchaseDate,
    expiresDate,
    revocationDate,
    revocationReason,
    appAccountToken,
    signedDate,
  } = raw;

  if (
    typeof transactionId !== 'string' ||
    !transactionId ||
    typeof originalTransactionId !== 'string' ||
    !originalTransactionId ||
    typeof productId !== 'string' ||
    !productId ||
    typeof purchaseDate !== 'number' ||
    !Number.isFinite(purchaseDate)
  )
    throw new StoreKitError('payload');

  if (bundleId !== expectedBundleId) throw new StoreKitError('bundle_id');
  if (!isEnvironment(environment)) throw new StoreKitError('environment');

  if (
    expiresDate !== undefined &&
    (typeof expiresDate !== 'number' || !Number.isFinite(expiresDate))
  )
    throw new StoreKitError('payload');
  if (
    revocationDate !== undefined &&
    (typeof revocationDate !== 'number' || !Number.isFinite(revocationDate))
  )
    throw new StoreKitError('payload');
  if (
    revocationReason !== undefined &&
    (typeof revocationReason !== 'number' || !Number.isFinite(revocationReason))
  )
    throw new StoreKitError('payload');
  if (appAccountToken !== undefined && typeof appAccountToken !== 'string')
    throw new StoreKitError('payload');
  if (signedDate !== undefined && (typeof signedDate !== 'number' || !Number.isFinite(signedDate)))
    throw new StoreKitError('payload');

  return {
    transactionId,
    originalTransactionId,
    bundleId,
    productId,
    environment,
    purchaseDate,
    ...(expiresDate !== undefined ? { expiresDate } : {}),
    ...(revocationDate !== undefined ? { revocationDate } : {}),
    ...(revocationReason !== undefined ? { revocationReason } : {}),
    ...(appAccountToken !== undefined ? { appAccountToken } : {}),
    ...(signedDate !== undefined ? { signedDate } : {}),
  };
}

function parseRenewalInfoPayload(raw: Record<string, unknown>): StoreKitRenewalInfo {
  const {
    originalTransactionId,
    autoRenewProductId,
    productId,
    autoRenewStatus,
    gracePeriodExpiresDate,
    isInBillingRetryPeriod,
    expirationIntent,
    environment,
  } = raw;

  if (typeof originalTransactionId !== 'string' || !originalTransactionId)
    throw new StoreKitError('payload');

  return {
    originalTransactionId,
    ...(typeof autoRenewProductId === 'string' ? { autoRenewProductId } : {}),
    ...(typeof productId === 'string' ? { productId } : {}),
    ...(autoRenewStatus === 0 || autoRenewStatus === 1 ? { autoRenewStatus } : {}),
    ...(typeof gracePeriodExpiresDate === 'number' && Number.isFinite(gracePeriodExpiresDate)
      ? { gracePeriodExpiresDate }
      : {}),
    ...(typeof isInBillingRetryPeriod === 'boolean' ? { isInBillingRetryPeriod } : {}),
    ...(typeof expirationIntent === 'number' && Number.isFinite(expirationIntent)
      ? { expirationIntent }
      : {}),
    ...(isEnvironment(environment) ? { environment } : {}),
  };
}

/**
 * Pure WebCrypto StoreKit 2 JWS verifier pinned to Apple Root CA - G3 (or a test root).
 * Checks x5c[0] -> x5c[1] -> x5c[2] == pinned root, certificate validity windows at `now`,
 * ES256/ES384 JWS signature, and `bundleId === expectedBundleId`.
 */
export function appleStoreKitVerifier(
  expectedBundleId: string,
  rootPem = APPLE_ROOT_CA_G3,
): StoreKitVerifier {
  const rootDer = pemToDer(rootPem);
  const root = parseCertificate(rootDer);

  const verifyTransaction = async (
    signedTransaction: string,
    now: number,
  ): Promise<StoreKitTransaction> => {
    const raw = await verifyJws(signedTransaction, root, rootDer, now);
    return parseTransactionPayload(raw, expectedBundleId);
  };

  const verifyNotification = async (
    signedPayload: string,
    now: number,
  ): Promise<StoreKitNotification> => {
    const raw = await verifyJws(signedPayload, root, rootDer, now);
    const notificationType = raw.notificationType;
    if (typeof notificationType !== 'string' || !notificationType)
      throw new StoreKitError('payload');
    const subtype = typeof raw.subtype === 'string' ? raw.subtype : undefined;
    const notificationUUID =
      typeof raw.notificationUUID === 'string' ? raw.notificationUUID : undefined;
    const data =
      raw.data && typeof raw.data === 'object' && !Array.isArray(raw.data)
        ? (raw.data as Record<string, unknown>)
        : undefined;

    if (data?.bundleId !== undefined && data.bundleId !== expectedBundleId)
      throw new StoreKitError('bundle_id');

    const environment = isEnvironment(data?.environment) ? data.environment : undefined;

    let transaction: StoreKitTransaction | undefined;
    if (typeof data?.signedTransactionInfo === 'string')
      transaction = await verifyTransaction(data.signedTransactionInfo, now);

    let renewalInfo: StoreKitRenewalInfo | undefined;
    if (typeof data?.signedRenewalInfo === 'string') {
      const renewalRaw = await verifyJws(data.signedRenewalInfo, root, rootDer, now);
      renewalInfo = parseRenewalInfoPayload(renewalRaw);
    }

    return {
      notificationType,
      ...(subtype !== undefined ? { subtype } : {}),
      ...(notificationUUID !== undefined ? { notificationUUID } : {}),
      ...(environment !== undefined ? { environment } : {}),
      ...(transaction !== undefined ? { transaction } : {}),
      ...(renewalInfo !== undefined ? { renewalInfo } : {}),
    };
  };

  return { verifyTransaction, verifyNotification };
}
