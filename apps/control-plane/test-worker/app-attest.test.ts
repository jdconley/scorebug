import { beforeAll, expect, it } from 'vitest';
import {
  APPLE_APP_ATTEST_ROOT,
  appleAttestation,
  AttestationError,
  pemToDer,
} from '../src/worker/app-attest.js';
import { parseCertificate } from '../src/worker/der.js';
import realAttestation from './fixtures/real-attestation.json';
import {
  DEVELOPMENT_AAGUID,
  sha256,
  testAttestationCA,
  type AttestOptions,
} from './fake-attest.js';

const APP_ID = 'B222J9J7B8.live.scorebug.app';
const now = Date.now();
let ca: Awaited<ReturnType<typeof testAttestationCA>>;
let other: Awaited<ReturnType<typeof testAttestationCA>>;
beforeAll(async () => {
  [ca, other] = await Promise.all([testAttestationCA(now), testAttestationCA(now)]);
});

const clientDataHash = () => sha256(new TextEncoder().encode('challenge'));

async function check(options: Partial<AttestOptions> = {}, verifier = ca) {
  const hash = await clientDataHash();
  const { keyId, attestation } = await verifier.attest({
    appId: APP_ID,
    clientDataHash: hash,
    ...options,
  });
  return appleAttestation(APP_ID, ca.rootPem).verify({
    keyId,
    attestation,
    clientDataHash: hash,
    now,
  });
}

async function refusal(promise: Promise<unknown>): Promise<string> {
  try {
    await promise;
  } catch (error) {
    if (error instanceof AttestationError) return error.code;
    throw error;
  }
  return 'accepted';
}

it('accepts a valid attestation', async () => {
  await expect(check()).resolves.toBeUndefined();
});

it('accepts the development environment', async () => {
  await expect(check({ aaguid: DEVELOPMENT_AAGUID })).resolves.toBeUndefined();
});

it('refuses an attestation for another app', async () => {
  expect(await refusal(check({ appId: 'XXXXXXXXXX.com.example.other' }))).toBe('rp_id');
});

it('refuses an attestation over another challenge', async () => {
  expect(await refusal(check({ wrongNonce: true }))).toBe('nonce');
});

it("refuses a key ID that isn't the certified key", async () => {
  expect(await refusal(check({ otherKeyId: true }))).toBe('key_id');
});

it('refuses a key that has already been used', async () => {
  expect(await refusal(check({ counter: 1 }))).toBe('counter');
});

it('refuses an unknown environment', async () => {
  expect(await refusal(check({ aaguid: new Uint8Array(16) }))).toBe('aaguid');
});

it("refuses a chain from a root that isn't trusted", async () => {
  expect(await refusal(check({}, other))).toBe('chain');
});

it('refuses an expired leaf certificate', async () => {
  expect(await refusal(check({ leafNotAfter: now - 1000 }))).toBe('chain');
});

it("refuses bytes that aren't an attestation", async () => {
  const verify = appleAttestation(APP_ID, ca.rootPem).verify({
    keyId: 'AAAA',
    attestation: new Uint8Array([1, 2, 3]),
    clientDataHash: await clientDataHash(),
    now,
  });
  expect(await refusal(verify)).toBe('format');
});

it("parses Apple's App Attestation root", () => {
  const root = parseCertificate(pemToDer(APPLE_APP_ATTEST_ROOT));
  expect(root.notAfter).toBe(Date.UTC(2045, 2, 15));
  expect(root.signatureAlgorithm).toBe('1.2.840.10045.4.3.3');
});

it('accepts a real device attestation against Apple’s root', async () => {
  const sample = realAttestation;
  const bytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
  await expect(
    appleAttestation(sample.appId).verify({
      keyId: sample.keyId,
      attestation: bytes(sample.attestation),
      clientDataHash: bytes(sample.clientDataHash),
      now: Date.parse(sample.timestamp),
    }),
  ).resolves.toBeUndefined();
  const forOtherApp = appleAttestation('B222J9J7B8.live.scorebug.app').verify({
    keyId: sample.keyId,
    attestation: bytes(sample.attestation),
    clientDataHash: bytes(sample.clientDataHash),
    now: Date.parse(sample.timestamp),
  });
  expect(await refusal(forOtherApp)).toBe('rp_id');
});
