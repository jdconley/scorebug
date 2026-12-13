import { env, runDurableObjectAlarm } from 'cloudflare:test';
import { beforeAll, beforeEach, expect, it } from 'vitest';
import { SubscriptionProducts } from '@scorebug/protocol';
import { pemToDer } from '../src/worker/app-attest.js';
import { parseCertificate } from '../src/worker/der.js';
import { APPLE_ROOT_CA_G3, appleStoreKitVerifier, StoreKitError } from '../src/worker/storekit.js';
import { resetFakes, type Fakes } from './fake-media.js';
import { testStoreKitCA } from './fake-storekit.js';
import {
  harness,
  invite,
  liveReadyTeam,
  ownerWithTeam,
  signInAndJoin,
  type Harness,
} from './helpers.js';

type Json = Record<string, any>;
const HOUR = 60 * 60 * 1000;
const DAY = 24 * HOUR;
const BUNDLE_ID = 'live.scorebug.app';

let ca: Awaited<ReturnType<typeof testStoreKitCA>>;
let otherCa: Awaited<ReturnType<typeof testStoreKitCA>>;
let h: Harness;
let fakes: Fakes;

beforeAll(async () => {
  const now = Date.now();
  [ca, otherCa] = await Promise.all([testStoreKitCA(now), testStoreKitCA(now)]);
});

beforeEach(() => {
  fakes = resetFakes();
  h = harness({
    env: { BILLING_ENFORCED: 'true' },
    storekitVerifier: appleStoreKitVerifier(BUNDLE_ID, ca.rootPem),
  });
});

const body = async (response: Response) => (await response.json()) as Json;

async function syncSubs(token: string, signedTransactions: string[]) {
  return h.json('/v1/me/subscription/sync', { signedTransactions }, { headers: h.auth(token) });
}

async function sendNotification(signedPayload: string) {
  return h.json('/v1/apple/notifications', { signedPayload });
}

async function startStream(token: string, teamId: string, payload?: Json) {
  return h.json(`/v1/teams/${teamId}/stream/start`, payload ?? {}, { headers: h.auth(token) });
}

async function endStream(token: string, teamId: string) {
  return h.json(`/v1/teams/${teamId}/stream/end`, {}, { headers: h.auth(token) });
}

async function createTeen(parentToken: string): Promise<{ token: string; personId: string }> {
  const codeResp = await h.json(
    '/v1/me/approvals/code',
    { guardianConsent: true },
    { headers: h.auth(parentToken) },
  );
  expect(codeResp.status).toBe(201);
  const { code } = (await codeResp.json()) as { code: string };
  const issued = await h.call('/v1/auth/device/challenge', { method: 'POST' });
  const { challenge } = (await issued.json()) as { challenge: string };
  const attested = await h.attestedDevice(challenge);
  const response = await h.json('/v1/auth/device', {
    ...attested,
    enrollment: { band: 'teen', accept: true, code },
    deviceName: 'Teen iPhone',
  });
  expect(response.status).toBe(201);
  const data = (await response.json()) as { token: string; person: { id: string } };
  return { token: data.token, personId: data.person.id };
}

const cookieValue = (setCookie: string, name: string) =>
  setCookie.match(new RegExp(`${name}=([^;]*)`))?.[1] ?? '';

async function adminCookie(email = 'admin@example.com') {
  const page = await h.call('/admin');
  const start = new URL(page.headers.get('location')!, 'https://scorebug.live');
  const verifier = cookieValue(page.headers.get('set-cookie') ?? '', 'sb_admin_verifier');
  const google = await h.call(`${start.pathname}${start.search}`);
  const state = new URL(google.headers.get('location')!).searchParams.get('state')!;
  const code = h.google.grant({ email });
  const cb = await h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`, {
    headers: { cookie: `sb_admin_verifier=${verifier}` },
  });
  expect(cb.status).toBe(200);
  return `sb_admin=${cookieValue(cb.headers.get('set-cookie') ?? '', 'sb_admin')}`;
}

// ------------------------------------------------------------ StoreKit 2 JWS verifier

it('parses the pinned Apple Root CA - G3 certificate with expected SHA-256 fingerprint', async () => {
  const der = pemToDer(APPLE_ROOT_CA_G3);
  const root = parseCertificate(der);
  expect(root.notAfter).toBe(Date.UTC(2039, 3, 30, 18, 19, 6));
  expect(root.signatureAlgorithm).toBe('1.2.840.10045.4.3.3');
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', der));
  const hex = [...digest]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();
  expect(hex).toBe('63343ABFB89A6A03EBB57E9B3F5FA7BE7C4F5C756F3017B3A8C488C3653E9179');
});

it('verifies ES256 and ES384 StoreKit JWS payloads and rejects invalid chains, signatures, bundle IDs, and Xcode env', async () => {
  const verifier = appleStoreKitVerifier(BUNDLE_ID, ca.rootPem);
  const now = h.clock.now;

  const es256 = await ca.signTransaction({ transactionId: 'tx-256' }, { alg: 'ES256' });
  expect((await verifier.verifyTransaction(es256, now)).transactionId).toBe('tx-256');

  const es384 = await ca.signTransaction({ transactionId: 'tx-384' }, { alg: 'ES384' });
  expect((await verifier.verifyTransaction(es384, now)).transactionId).toBe('tx-384');

  const codeOf = async (promise: Promise<unknown>) => {
    try {
      await promise;
      return 'ok';
    } catch (error) {
      if (error instanceof StoreKitError) return error.code;
      throw error;
    }
  };

  expect(await codeOf(verifier.verifyTransaction(await otherCa.signTransaction({}), now))).toBe(
    'chain',
  );
  expect(
    await codeOf(
      verifier.verifyTransaction(await ca.signTransaction({}, { leafNotAfter: now - 10_000 }), now),
    ),
  ).toBe('chain');
  expect(
    await codeOf(
      verifier.verifyTransaction(await ca.signTransaction({}, { tamperSignature: true }), now),
    ),
  ).toBe('signature');
  expect(
    await codeOf(
      verifier.verifyTransaction(await ca.signTransaction({ bundleId: 'com.other.app' }), now),
    ),
  ).toBe('bundle_id');
  expect(
    await codeOf(
      verifier.verifyTransaction(await ca.signTransaction({ environment: 'Xcode' }), now),
    ),
  ).toBe('environment');
  expect(await codeOf(verifier.verifyTransaction('not.a.jws', now))).toBe('format');
});

// ------------------------------------------------------------ Subscription sync & auth

it('syncs StoreKit transactions, exposes entitlement on GET /v1/me, and rejects teens and hijack attempts', async () => {
  const owner = await ownerWithTeam(h, 'owner@example.com');
  const other = await h.signIn('other@example.com');
  const teen = await createTeen(owner.token);

  // Unauthenticated and teen refused.
  expect((await h.json('/v1/me/subscription/sync', { signedTransactions: [] })).status).toBe(401);
  const teenResp = await syncSubs(teen.token, []);
  expect(teenResp.status).toBe(403);
  expect(await body(teenResp)).toEqual({ error: 'adult_required' });

  // Invalid JWS refused.
  const bad = await syncSubs(owner.token, ['bad.jws.value']);
  expect(bad.status).toBe(400);
  expect(await body(bad)).toEqual({ error: 'invalid_transaction' });

  // Initially free.
  const meBefore = await body(await h.call('/v1/me', { headers: h.auth(owner.token) }));
  expect(meBefore.entitlement).toEqual({
    active: false,
    tier: 'free',
    status: null,
    productId: null,
    expiresAt: null,
    willRenew: false,
    autoRenew: false,
    source: null,
    maxVideoProfile: null,
  });

  // Sync HD monthly transaction.
  const hdTx = await ca.signTransaction({
    transactionId: 'tx-hd-1',
    originalTransactionId: 'orig-hd-1',
    productId: SubscriptionProducts.hdMonthly,
    expiresDate: h.clock.now + 30 * DAY,
  });
  const synced = await syncSubs(owner.token, [hdTx]);
  expect(synced.status).toBe(200);
  const syncedBody = await body(synced);
  expect(syncedBody.entitlement).toMatchObject({
    active: true,
    tier: 'hd',
    status: 'active',
    productId: SubscriptionProducts.hdMonthly,
    willRenew: true,
    autoRenew: true,
    source: 'apple',
    maxVideoProfile: '720p30',
  });

  // Another active account cannot hijack the same original_transaction_id.
  const hijack = await syncSubs(other.token, [hdTx]);
  expect(hijack.status).toBe(409);
  expect(await body(hijack)).toEqual({ error: 'subscription_in_use' });

  // Owner upgrades to Pro yearly; GET /v1/me reflects highest active tier.
  const proTx = await ca.signTransaction({
    transactionId: 'tx-pro-1',
    originalTransactionId: 'orig-pro-1',
    productId: SubscriptionProducts.proYearly,
    expiresDate: h.clock.now + 365 * DAY,
  });
  const upgraded = await syncSubs(owner.token, [proTx]);
  expect(upgraded.status).toBe(200);
  expect((await body(upgraded)).entitlement).toMatchObject({
    tier: 'pro',
    status: 'active',
    productId: SubscriptionProducts.proYearly,
    maxVideoProfile: '1080p30',
  });
  const meAfter = await body(await h.call('/v1/me', { headers: h.auth(owner.token) }));
  expect(meAfter.entitlement.tier).toBe('pro');
});

// ------------------------------------------------------------ Trial, 6h cap, post-trial refusal

it('gives every team 1 free 720p30 trial stream capped at 6h on standard-3, then requires a subscription', async () => {
  const owner = await liveReadyTeam(h);

  // Team detail and schedule report trial available.
  const detail = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(detail.plan).toEqual({
    tier: 'trial',
    source: 'trial',
    maxVideoProfile: '720p30',
    canStream: true,
    trialAvailable: true,
    compUntil: null,
    expiresAt: null,
  });
  const sched = await body(
    await h.call(`/v1/teams/${owner.teamId}/schedule`, { headers: h.auth(owner.token) }),
  );
  expect(sched.plan).toEqual(detail.plan);

  // Requesting 1080p30 on trial returns 409 upgrade_required and does not consume trial.
  const tooHigh = await startStream(owner.token, owner.teamId, { videoProfile: '1080p30' });
  expect(tooHigh.status).toBe(409);
  expect(await body(tooHigh)).toEqual({ error: 'upgrade_required' });

  // A failed YouTube start does not consume the trial either.
  fakes.youtube.revoked.add('refresh-owner');
  const ytFail = await startStream(owner.token, owner.teamId);
  expect(ytFail.status).toBe(409);
  expect(await body(ytFail)).toEqual({ error: 'youtube_needs_reconnect' });
  fakes.youtube.revoked.delete('refresh-owner');
  await env.DB.prepare("UPDATE youtube_connections SET status='ready'").run();

  // Invalid video profile is rejected with 400.
  expect((await startStream(owner.token, owner.teamId, { videoProfile: '4k' })).status).toBe(400);

  // Trial stream starts at 720p30 on standard-3 with 6h cap.
  const started = await startStream(owner.token, owner.teamId);
  expect(started.status).toBe(200);
  const { stream } = await body(started);
  expect(stream.videoProfile).toBe('720p30');
  expect(Date.parse(stream.endsAt) - Date.parse(stream.startedAt)).toBe(6 * HOUR);
  expect(fakes.container.starts[0]!.VIDEO_PROFILE).toBe('720p30');
  expect(fakes.container.startInstances[0]).toBe('standard-3');

  // Camera state reports maxVideoHeight: 720.
  const cam = await body(
    await h.json(
      `/v1/teams/${owner.teamId}/camera`,
      { deviceId: 'cam-1', deviceName: 'Court cam' },
      { headers: h.auth(owner.token) },
    ),
  );
  expect(cam.maxVideoHeight).toBe(720);

  // Crash restart in alarmNow() keeps 720p30 and standard-3!
  fakes.container.running = false;
  await runDurableObjectAlarm(env.TEAM.getByName(owner.teamId));
  expect(fakes.container.starts).toHaveLength(2);
  expect(fakes.container.starts[1]!.VIDEO_PROFILE).toBe('720p30');
  expect(fakes.container.startInstances[1]).toBe('standard-3');

  // End trial stream -> trial is consumed, plan is now 'free', next start is refused.
  expect((await endStream(owner.token, owner.teamId)).status).toBe(200);
  const afterDetail = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(afterDetail.plan).toEqual({
    tier: 'free',
    source: 'free',
    maxVideoProfile: null,
    canStream: false,
    trialAvailable: false,
    compUntil: null,
    expiresAt: null,
  });

  const refused = await startStream(owner.token, owner.teamId);
  expect(refused.status).toBe(409);
  expect(await body(refused)).toEqual({ error: 'subscription_required' });
});

// ------------------------------------------------------------ HD vs Pro container sizing & caps

it('enforces HD (720p30 / standard-3) vs Pro (1080p30 / standard-4) and lets members use owner plan', async () => {
  const owner = await ownerWithTeam(h, 'coach@example.com');
  const { code } = await invite(h, owner.token, owner.teamId);
  const member = await signInAndJoin(h, 'parent@example.com', code);

  // Sync HD subscription for owner.
  const hdTx = await ca.signTransaction({
    transactionId: 'tx-hd-2',
    originalTransactionId: 'orig-hd-2',
    productId: SubscriptionProducts.hdYearly,
    expiresDate: h.clock.now + 365 * DAY,
  });
  expect((await syncSubs(owner.token, [hdTx])).status).toBe(200);

  // HD explicitly requesting 1080p30 gets 409 upgrade_required.
  const upgradeReq = await startStream(member.token, owner.teamId, { videoProfile: '1080p30' });
  expect(upgradeReq.status).toBe(409);
  expect(await body(upgradeReq)).toEqual({ error: 'upgrade_required' });

  // Member starts stream on owner's HD plan -> 720p30, standard-3, 14h cap, trial stays unused.
  const hdStart = await startStream(member.token, owner.teamId);
  expect(hdStart.status).toBe(200);
  const hdStream = (await body(hdStart)).stream;
  expect(hdStream.videoProfile).toBe('720p30');
  expect(Date.parse(hdStream.endsAt) - Date.parse(hdStream.startedAt)).toBe(14 * HOUR);
  expect(fakes.container.starts[0]!.VIDEO_PROFILE).toBe('720p30');
  expect(fakes.container.startInstances[0]).toBe('standard-3');
  const detailHd = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(detailHd.plan.trialAvailable).toBe(true);
  expect((await endStream(owner.token, owner.teamId)).status).toBe(200);

  // Upgrade owner to Pro -> default starts at 1080p30 on standard-4 with maxVideoHeight: 1080.
  const proTx = await ca.signTransaction({
    transactionId: 'tx-pro-2',
    originalTransactionId: 'orig-pro-2',
    productId: SubscriptionProducts.proMonthly,
    expiresDate: h.clock.now + 30 * DAY,
  });
  expect((await syncSubs(owner.token, [proTx])).status).toBe(200);

  const proStart = await startStream(owner.token, owner.teamId);
  expect(proStart.status).toBe(200);
  const proStream = (await body(proStart)).stream;
  expect(proStream.videoProfile).toBe('1080p30');
  expect(Date.parse(proStream.endsAt) - Date.parse(proStream.startedAt)).toBe(14 * HOUR);
  expect(fakes.container.starts[1]!.VIDEO_PROFILE).toBe('1080p30');
  expect(fakes.container.startInstances[1]).toBe('standard-4');

  const cam = await body(
    await h.json(
      `/v1/teams/${owner.teamId}/camera`,
      { deviceId: 'cam-pro', deviceName: 'Pro cam' },
      { headers: h.auth(owner.token) },
    ),
  );
  expect(cam.maxVideoHeight).toBe(1080);
  expect((await endStream(owner.token, owner.teamId)).status).toBe(200);

  // Pro team explicitly requesting 720p30 runs 720p30 on standard-3.
  const pro720 = await startStream(owner.token, owner.teamId, { videoProfile: '720p30' });
  expect(pro720.status).toBe(200);
  expect((await body(pro720)).stream.videoProfile).toBe('720p30');
  expect(fakes.container.starts[2]!.VIDEO_PROFILE).toBe('720p30');
  expect(fakes.container.startInstances[2]).toBe('standard-3');
});

// ------------------------------------------------------------ App Store Server Notifications v2

it('processes App Store Server Notifications v2 for renewal, grace, billing retry, expiry, and revocation', async () => {
  const owner = await ownerWithTeam(h, 'notify@example.com');
  // Consume trial so team access depends strictly on subscription.
  await env.DB.prepare('UPDATE teams SET trial_used_at=? WHERE id=?')
    .bind(h.clock.now - DAY, owner.teamId)
    .run();

  // Bad notification rejected.
  expect((await sendNotification('bad.jws.sig')).status).toBe(400);

  // TEST notification succeeds with no DB mutation.
  const testNotif = await ca.signNotification({ notificationType: 'TEST' });
  expect((await sendNotification(testNotif)).status).toBe(200);

  // Pre-sync SUBSCRIBED notification with appAccountToken links straight to the owner.
  const subNotif = await ca.signNotification({
    notificationType: 'SUBSCRIBED',
    subtype: 'INITIAL_BUY',
    transaction: {
      transactionId: 'tx-n1',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.hdMonthly,
      expiresDate: h.clock.now + 10 * DAY,
      appAccountToken: owner.personId,
    },
    renewalInfo: { originalTransactionId: 'orig-n1', autoRenewStatus: 1 },
  });
  expect((await sendNotification(subNotif)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'hd',
    status: 'active',
    autoRenew: true,
  });

  // DID_CHANGE_RENEWAL_STATUS (AUTO_RENEW_DISABLED) keeps access active with autoRenew: false.
  const cancelAuto = await ca.signNotification({
    notificationType: 'DID_CHANGE_RENEWAL_STATUS',
    subtype: 'AUTO_RENEW_DISABLED',
    transaction: {
      transactionId: 'tx-n1',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.hdMonthly,
      expiresDate: h.clock.now + 10 * DAY,
    },
    renewalInfo: { originalTransactionId: 'orig-n1', autoRenewStatus: 0 },
  });
  expect((await sendNotification(cancelAuto)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'hd',
    status: 'active',
    autoRenew: false,
  });

  // DID_RENEW extends expiry and upgrades to Pro.
  const renewed = await ca.signNotification({
    notificationType: 'DID_RENEW',
    transaction: {
      transactionId: 'tx-n2',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.proMonthly,
      expiresDate: h.clock.now + 40 * DAY,
    },
    renewalInfo: { originalTransactionId: 'orig-n1', autoRenewStatus: 1 },
  });
  expect((await sendNotification(renewed)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'pro',
    status: 'active',
    autoRenew: true,
  });

  // DID_FAIL_TO_RENEW with GRACE_PERIOD keeps access during grace window.
  const grace = await ca.signNotification({
    notificationType: 'DID_FAIL_TO_RENEW',
    subtype: 'GRACE_PERIOD',
    transaction: {
      transactionId: 'tx-n2',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.proMonthly,
      expiresDate: h.clock.now - HOUR,
    },
    renewalInfo: {
      originalTransactionId: 'orig-n1',
      autoRenewStatus: 1,
      gracePeriodExpiresDate: h.clock.now + 7 * DAY,
    },
  });
  expect((await sendNotification(grace)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'pro',
    status: 'grace',
  });

  // DID_FAIL_TO_RENEW without grace enters billing_retry and revokes active access.
  const retry = await ca.signNotification({
    notificationType: 'DID_FAIL_TO_RENEW',
    transaction: {
      transactionId: 'tx-n2',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.proMonthly,
      expiresDate: h.clock.now - HOUR,
    },
    renewalInfo: { originalTransactionId: 'orig-n1', autoRenewStatus: 1 },
  });
  expect((await sendNotification(retry)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'free',
    status: 'billing_retry',
  });
  expect((await startStream(owner.token, owner.teamId)).status).toBe(409);

  // REFUND immediately revokes subscription.
  const refunded = await ca.signNotification({
    notificationType: 'REFUND',
    transaction: {
      transactionId: 'tx-n2',
      originalTransactionId: 'orig-n1',
      productId: SubscriptionProducts.proMonthly,
      expiresDate: h.clock.now + 40 * DAY,
      revocationDate: h.clock.now,
    },
  });
  expect((await sendNotification(refunded)).status).toBe(200);
  expect(
    (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement,
  ).toMatchObject({
    tier: 'free',
    status: 'revoked',
  });

  // EXPIRED sets status expired.
  const unlinkedNotif = await ca.signNotification({
    notificationType: 'EXPIRED',
    subtype: 'VOLUNTARY',
    transaction: {
      transactionId: 'tx-exp-1',
      originalTransactionId: 'orig-exp-1',
      productId: SubscriptionProducts.hdMonthly,
      expiresDate: h.clock.now - DAY,
    },
  });
  expect((await sendNotification(unlinkedNotif)).status).toBe(200);
  const expRow = await env.DB.prepare(
    'SELECT status, person_id FROM subscriptions WHERE original_transaction_id=?',
  )
    .bind('orig-exp-1')
    .first<{ status: string; person_id: string | null }>();
  expect(expRow).toEqual({ status: 'expired', person_id: null });
});

// ------------------------------------------------------------ Account merge & account delete

it('migrates subscriptions on account merge and unlinks (preserves) them on account deletion', async () => {
  const existing = await h.signIn('merged@example.com');
  const dev = await h.device('Device Phone');

  const tx = await ca.signTransaction({
    transactionId: 'tx-merge-1',
    originalTransactionId: 'orig-merge-1',
    productId: SubscriptionProducts.proMonthly,
    expiresDate: h.clock.now + 30 * DAY,
  });
  expect((await syncSubs(dev.token, [tx])).status).toBe(200);

  // Sign in on the device phone with the existing Google account -> merges dev into existing.
  const merged = await h.signIn('merged@example.com', { token: dev.token });
  expect(merged.personId).toBe(existing.personId);
  const meMerged = await body(await h.call('/v1/me', { headers: h.auth(merged.token) }));
  expect(meMerged.entitlement).toMatchObject({
    tier: 'pro',
    status: 'active',
    productId: SubscriptionProducts.proMonthly,
  });

  // Delete the account -> subscription row stays with person_id = NULL.
  expect((await h.call('/v1/me', { method: 'DELETE', headers: h.auth(merged.token) })).status).toBe(
    204,
  );
  const orphan = await env.DB.prepare(
    'SELECT original_transaction_id, person_id, status FROM subscriptions WHERE original_transaction_id=?',
  )
    .bind('orig-merge-1')
    .first<{ original_transaction_id: string; person_id: string | null; status: string }>();
  expect(orphan).toEqual({
    original_transaction_id: 'orig-merge-1',
    person_id: null,
    status: 'active',
  });

  // A new account can claim the unlinked transaction via /sync.
  const fresh = await h.signIn('fresh@example.com');
  const claimed = await syncSubs(fresh.token, [tx]);
  expect(claimed.status).toBe(200);
  expect((await body(claimed)).entitlement.tier).toBe('pro');
});

// ------------------------------------------------------------ Admin comp

it('admin page displays team plan status and supports Comp 1 year / Clear comp', async () => {
  const owner = await ownerWithTeam(h, 'comp-team@example.com', 'Comped Cats');
  await env.DB.prepare('UPDATE teams SET trial_used_at=? WHERE id=?')
    .bind(h.clock.now - DAY, owner.teamId)
    .run();
  // Without comp or sub, streaming is refused.
  expect((await startStream(owner.token, owner.teamId)).status).toBe(409);

  const cookie = await adminCookie();
  const origin = 'https://scorebug.live';
  const beforeHtml = await (await h.call('/admin', { headers: { cookie } })).text();
  expect(beforeHtml).toContain('Free (trial used)');
  expect(beforeHtml).toContain('Comp 1 year');

  // Grant 1-year comp.
  const compResp = await h.call(`/admin/moderate/${owner.teamId}`, {
    method: 'POST',
    headers: { origin, cookie },
    body: new URLSearchParams({ action: 'comp' }),
  });
  expect(compResp.status).toBe(303);

  const afterHtml = await (await h.call('/admin', { headers: { cookie } })).text();
  expect(afterHtml).toContain('Pro (Comp until');
  expect(afterHtml).toContain('Clear comp');

  // Team now has Pro plan and streams at 1080p30 on standard-4.
  const detail = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(detail.plan).toMatchObject({
    tier: 'pro',
    source: 'comp',
    maxVideoProfile: '1080p30',
    canStream: true,
  });
  const started = await startStream(owner.token, owner.teamId);
  expect(started.status).toBe(200);
  expect((await body(started)).stream.videoProfile).toBe('1080p30');
  expect(fakes.container.startInstances[0]).toBe('standard-4');
  expect((await endStream(owner.token, owner.teamId)).status).toBe(200);

  // Clear comp -> back to free, refused again.
  const clearResp = await h.call(`/admin/moderate/${owner.teamId}`, {
    method: 'POST',
    headers: { origin, cookie },
    body: new URLSearchParams({ action: 'clear_comp' }),
  });
  expect(clearResp.status).toBe(303);
  expect((await startStream(owner.token, owner.teamId)).status).toBe(409);
});

// ------------------------------------------------------------ User-level comp

it('supports user-level comp via /admin unlocking multiple owned teams and clears cleanly', async () => {
  const owner = await h.signIn('user-comp@example.com');
  const createTeam = async (name: string) => {
    const res = await h.json('/v1/teams', { name }, { headers: h.auth(owner.token) });
    expect(res.status).toBe(201);
    const { team } = (await res.json()) as { team: { id: string } };
    await env.DB.prepare('UPDATE teams SET trial_used_at=? WHERE id=?')
      .bind(h.clock.now - DAY, team.id)
      .run();
    return team.id;
  };
  const teamA = await createTeam('Alpha');
  const teamB = await createTeam('Bravo');

  // Neither team can stream without a subscription or comp.
  expect((await startStream(owner.token, teamA)).status).toBe(409);
  expect((await startStream(owner.token, teamB)).status).toBe(409);

  // Admin page shows People section with Comp user 1 yr.
  const cookie = await adminCookie();
  const origin = 'https://scorebug.live';
  const beforeHtml = await (await h.call('/admin', { headers: { cookie } })).text();
  expect(beforeHtml).toContain('People (');
  expect(beforeHtml).toContain('Comp user 1 yr');

  // Comp user via /admin/people/:personId.
  const compUserResp = await h.call(`/admin/people/${owner.personId}`, {
    method: 'POST',
    headers: { origin, cookie },
    body: new URLSearchParams({ action: 'comp_user' }),
  });
  expect(compUserResp.status).toBe(303);

  const afterHtml = await (await h.call('/admin', { headers: { cookie } })).text();
  expect(afterHtml).toContain('Pro (User comp until');
  expect(afterHtml).toContain('Clear user comp');

  // GET /v1/me reports active comp entitlement with generous defaults (10 streams, 100 teams).
  const me = await body(await h.call('/v1/me', { headers: h.auth(owner.token) }));
  expect(me.entitlement).toMatchObject({
    active: true,
    tier: 'pro',
    source: 'comp',
    maxVideoProfile: '1080p30',
    maxConcurrentStreams: 10,
    maxTeams: 100,
    planKey: 'comp',
  });

  // Both owned teams unlock at 1080p30 and can stream concurrently!
  const startA = await startStream(owner.token, teamA);
  expect(startA.status).toBe(200);
  expect((await body(startA)).stream.videoProfile).toBe('1080p30');
  const startB = await startStream(owner.token, teamB);
  expect(startB.status).toBe(200);
  expect((await body(startB)).stream.videoProfile).toBe('1080p30');
  expect((await endStream(owner.token, teamA)).status).toBe(200);
  expect((await endStream(owner.token, teamB)).status).toBe(200);

  // Clear user comp -> both teams back to free.
  const clearResp = await h.call(`/admin/people/${owner.personId}`, {
    method: 'POST',
    headers: { origin, cookie },
    body: new URLSearchParams({ action: 'clear_user_comp' }),
  });
  expect(clearResp.status).toBe(303);
  expect((await startStream(owner.token, teamA)).status).toBe(409);
  expect((await startStream(owner.token, teamB)).status).toBe(409);
});

// ------------------------------------------------------------ Multi-team & concurrent guardrails

it('allows a personal subscriber up to 3 teams sequentially, blocks 2nd concurrent stream and 4th team within 90 days', async () => {
  const owner = await h.signIn('parent3@example.com');
  const proTx = await ca.signTransaction({
    transactionId: 'tx-parent-pro',
    originalTransactionId: 'orig-parent-pro',
    productId: SubscriptionProducts.proYearly,
    expiresDate: h.clock.now + 365 * DAY,
  });
  expect((await syncSubs(owner.token, [proTx])).status).toBe(200);

  const makeTeam = async (name: string) => {
    const res = await h.json('/v1/teams', { name }, { headers: h.auth(owner.token) });
    expect(res.status).toBe(201);
    return ((await res.json()) as { team: { id: string } }).team.id;
  };
  const team1 = await makeTeam('Kid 1');
  const team2 = await makeTeam('Kid 2');
  const team3 = await makeTeam('Kid 3');
  const team4 = await makeTeam('Kid 4');
  const compedTeam = await makeTeam('Comped 5');

  // Team 1 goes live.
  expect((await startStream(owner.token, team1)).status).toBe(200);

  // While Team 1 is live, starting Team 2 hits concurrent stream limit (1).
  const concurrent = await startStream(owner.token, team2);
  expect(concurrent.status).toBe(409);
  expect(await body(concurrent)).toEqual({ error: 'stream_limit_reached' });

  // A team with its own admin comp is NOT blocked and does NOT count against subscriber limits.
  await env.DB.prepare('UPDATE teams SET comp_until=? WHERE id=?')
    .bind(h.clock.now + 365 * DAY, compedTeam)
    .run();
  expect((await startStream(owner.token, compedTeam)).status).toBe(200);
  expect((await endStream(owner.token, compedTeam)).status).toBe(200);

  // End Team 1 -> Team 2 can stream sequentially, then Team 3 can stream sequentially.
  expect((await endStream(owner.token, team1)).status).toBe(200);
  expect((await startStream(owner.token, team2)).status).toBe(200);
  expect((await endStream(owner.token, team2)).status).toBe(200);
  expect((await startStream(owner.token, team3)).status).toBe(200);
  expect((await endStream(owner.token, team3)).status).toBe(200);

  // Team 1 can still stream again (within the 3 active teams).
  expect((await startStream(owner.token, team1)).status).toBe(200);
  expect((await endStream(owner.token, team1)).status).toBe(200);

  // Team 4 within 90 days hits the 3-team cap.
  const fourth = await startStream(owner.token, team4);
  expect(fourth.status).toBe(409);
  expect(await body(fourth)).toEqual({ error: 'team_limit_reached' });

  // 91 days later, teams 1-3 age out of the 90-day active window, so Team 4 can stream!
  h.clock.now += 91 * DAY;
  const fourthLater = await startStream(owner.token, team4);
  expect(fourthLater.status).toBe(200);
  expect((await endStream(owner.token, team4)).status).toBe(200);
});

it('Club 5-Pack (club_pro_5) allows up to 5 concurrent streams and 10 active teams', async () => {
  const clubH = harness({
    env: { BILLING_ENFORCED: 'true', LIVE_STREAM_CAP: '20' },
    storekitVerifier: appleStoreKitVerifier(BUNDLE_ID, ca.rootPem),
  });
  const club = await clubH.signIn('director@club.org');

  // Seed active club_pro_5 Stripe subscription.
  await env.DB.prepare(
    `INSERT INTO stripe_subscriptions(
      id, person_id, customer_id, price_id, plan_key, tier,
      max_concurrent_streams, max_teams, status, current_period_end,
      cancel_at_period_end, updated_at
    ) VALUES(?,?,?,?,?,?,?,?,?,?,0,?)`,
  )
    .bind(
      'sub_club_pro_5',
      club.personId,
      'cus_club_1',
      'price_club_pro_5',
      'club_pro_5',
      'pro',
      5,
      10,
      'active',
      clubH.clock.now + 365 * DAY,
      clubH.clock.now,
    )
    .run();

  const teamIds: string[] = [];
  for (let i = 1; i <= 11; i++) {
    const res = await clubH.json(
      '/v1/teams',
      { name: `Court ${i}` },
      { headers: clubH.auth(club.token) },
    );
    expect(res.status).toBe(201);
    teamIds.push(((await res.json()) as { team: { id: string } }).team.id);
  }

  const start = (teamId: string) =>
    clubH.json(`/v1/teams/${teamId}/stream/start`, {}, { headers: clubH.auth(club.token) });
  const end = (teamId: string) =>
    clubH.json(`/v1/teams/${teamId}/stream/end`, {}, { headers: clubH.auth(club.token) });

  // 5 teams go live concurrently at 1080p30.
  for (let i = 0; i < 5; i++) {
    const resp = await start(teamIds[i]!);
    expect(resp.status).toBe(200);
    expect((await body(resp)).stream.videoProfile).toBe('1080p30');
  }

  // 6th concurrent stream is blocked with stream_limit_reached.
  const sixth = await start(teamIds[5]!);
  expect(sixth.status).toBe(409);
  expect(await body(sixth)).toEqual({ error: 'stream_limit_reached' });

  // End the first 5 streams, then stream teams 6 through 10 (total 10 distinct active teams).
  for (let i = 0; i < 5; i++) expect((await end(teamIds[i]!)).status).toBe(200);
  for (let i = 5; i < 10; i++) {
    expect((await start(teamIds[i]!)).status).toBe(200);
    expect((await end(teamIds[i]!)).status).toBe(200);
  }

  // 11th team within 90 days is blocked with team_limit_reached.
  const eleventh = await start(teamIds[10]!);
  expect(eleventh.status).toBe(409);
  expect(await body(eleventh)).toEqual({ error: 'team_limit_reached' });
});
