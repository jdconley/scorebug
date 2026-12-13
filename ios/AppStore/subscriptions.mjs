// node ios/AppStore/subscriptions.mjs: idempotently creates Scorebug Live's subscription group,
// 4 auto-renewable subscriptions (HD 720p & Pro 1080p, monthly & yearly), US availability & pricing,
// 16-day billing grace period, and App Store Server Notifications V2 URLs.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';
import { asc } from './asc.mjs';

const APP_ID = '6835267544';
const GROUP_REF_NAME = 'Scorebug Team Streaming';
const NOTIFICATIONS_URL = 'https://scorebug.live/v1/apple/notifications';

const PRODUCTS = [
  {
    productId: 'live.scorebug.app.team.pro.yearly',
    name: 'Team Pro (1080p) Yearly',
    displayName: 'Team Pro Yearly',
    description: '1080p HD team streaming all year. Families watch free.',
    period: 'ONE_YEAR',
    groupLevel: 1,
    usdPrice: '129.99',
  },
  {
    productId: 'live.scorebug.app.team.pro.monthly',
    name: 'Team Pro (1080p) Monthly',
    displayName: 'Team Pro Monthly',
    description: '1080p HD team streaming monthly. Families watch free.',
    period: 'ONE_MONTH',
    groupLevel: 1,
    usdPrice: '19.99',
  },
  {
    productId: 'live.scorebug.app.team.hd.yearly',
    name: 'Team HD (720p) Yearly',
    displayName: 'Team HD Yearly',
    description: '720p HD team streaming all year. Families watch free.',
    period: 'ONE_YEAR',
    groupLevel: 2,
    usdPrice: '69.99',
  },
  {
    productId: 'live.scorebug.app.team.hd.monthly',
    name: 'Team HD (720p) Monthly',
    displayName: 'Team HD Monthly',
    description: '720p HD team streaming monthly. Families watch free.',
    period: 'ONE_MONTH',
    groupLevel: 2,
    usdPrice: '9.99',
  },
];

function assertOk(label, res) {
  if (res.status < 200 || res.status >= 300) {
    throw new Error(`${label} failed (${res.status}): ${JSON.stringify(res.json)}`);
  }
  return res.json;
}

const groups = assertOk('list groups', await asc('GET', `/v1/apps/${APP_ID}/subscriptionGroups`));
let group = groups.data.find((g) => g.attributes.referenceName === GROUP_REF_NAME);
if (!group) {
  group = assertOk(
    'create group',
    await asc('POST', '/v1/subscriptionGroups', {
      data: {
        type: 'subscriptionGroups',
        attributes: { referenceName: GROUP_REF_NAME },
        relationships: { app: { data: { type: 'apps', id: APP_ID } } },
      },
    }),
  ).data;
}

const groupLocs = assertOk(
  'list group locs',
  await asc('GET', `/v1/subscriptionGroups/${group.id}/subscriptionGroupLocalizations`),
);
if (!groupLocs.data.some((l) => l.attributes.locale === 'en-US')) {
  assertOk(
    'create group loc',
    await asc('POST', '/v1/subscriptionGroupLocalizations', {
      data: {
        type: 'subscriptionGroupLocalizations',
        attributes: { locale: 'en-US', name: 'Scorebug Team Streaming', customAppName: 'Scorebug Live' },
        relationships: { subscriptionGroup: { data: { type: 'subscriptionGroups', id: group.id } } },
      },
    }),
  );
}

const existing = assertOk(
  'list subs',
  await asc('GET', `/v1/subscriptionGroups/${group.id}/subscriptions?limit=50`),
);
const byProductId = new Map(existing.data.map((s) => [s.attributes.productId, s]));

for (const spec of PRODUCTS) {
  let sub = byProductId.get(spec.productId);
  if (!sub) {
    sub = assertOk(
      `create ${spec.productId}`,
      await asc('POST', '/v1/subscriptions', {
        data: {
          type: 'subscriptions',
          attributes: {
            name: spec.name,
            productId: spec.productId,
            subscriptionPeriod: spec.period,
            groupLevel: spec.groupLevel,
            familySharable: false,
            reviewNote:
              'Unlocks cloud scoreboard live streaming for all adult members of your team; families watch free via the team watch link or YouTube.',
          },
          relationships: { group: { data: { type: 'subscriptionGroups', id: group.id } } },
        },
      }),
    ).data;
  }

  const locs = assertOk(
    `locs ${spec.productId}`,
    await asc('GET', `/v1/subscriptions/${sub.id}/subscriptionLocalizations`),
  );
  if (!locs.data.some((l) => l.attributes.locale === 'en-US')) {
    assertOk(
      `create loc ${spec.productId}`,
      await asc('POST', '/v1/subscriptionLocalizations', {
        data: {
          type: 'subscriptionLocalizations',
          attributes: { locale: 'en-US', name: spec.displayName, description: spec.description },
          relationships: { subscription: { data: { type: 'subscriptions', id: sub.id } } },
        },
      }),
    );
  }

  const avail = await asc('GET', `/v1/subscriptions/${sub.id}/subscriptionAvailability`);
  const availTerrs = avail.json?.data
    ? (await asc('GET', `/v1/subscriptionAvailabilities/${avail.json.data.id}/availableTerritories?limit=10`)).json?.data ?? []
    : [];
  const isUsOnly =
    avail.status === 200 &&
    avail.json?.data?.attributes?.availableInNewTerritories === false &&
    availTerrs.length === 1 &&
    availTerrs[0].id === 'USA';
  if (!isUsOnly) {
    assertOk(
      `availability ${spec.productId}`,
      await asc('POST', '/v1/subscriptionAvailabilities', {
        data: {
          type: 'subscriptionAvailabilities',
          attributes: { availableInNewTerritories: false },
          relationships: {
            subscription: { data: { type: 'subscriptions', id: sub.id } },
            availableTerritories: { data: [{ type: 'territories', id: 'USA' }] },
          },
        },
      }),
    );
  }

  // Apple requires price entries for all 175 territories even when availability is USA-only.
  const existingPrices = [];
  let nextPriceUrl = `/v1/subscriptions/${sub.id}/prices?limit=200&include=territory`;
  while (nextPriceUrl) {
    const page = assertOk(`prices ${spec.productId}`, await asc('GET', nextPriceUrl));
    existingPrices.push(...page.data);
    nextPriceUrl = page.links?.next || null;
  }
  const pricedTerritories = new Set(existingPrices.map((p) => p.relationships?.territory?.data?.id).filter(Boolean));
  if (pricedTerritories.size < 175) {
    let nextUrl = `/v1/subscriptions/${sub.id}/pricePoints?filter[territory]=USA&limit=200`;
    let usaPoint = null;
    while (nextUrl && !usaPoint) {
      const pp = assertOk(`pricePoints ${spec.productId}`, await asc('GET', nextUrl));
      usaPoint = pp.data.find((p) => p.attributes.customerPrice === spec.usdPrice);
      nextUrl = pp.links?.next || null;
    }
    if (!usaPoint) throw new Error(`Missing USA price point $${spec.usdPrice} for ${spec.productId}`);

    const allPoints = [{ id: usaPoint.id, territory: 'USA' }];
    let nextEq = `/v1/subscriptionPricePoints/${usaPoint.id}/equalizations?limit=200&include=territory`;
    while (nextEq) {
      const eq = assertOk(`equalizations ${spec.productId}`, await asc('GET', nextEq));
      for (const p of eq.data) {
        allPoints.push({ id: p.id, territory: p.relationships?.territory?.data?.id });
      }
      nextEq = eq.links?.next || null;
    }
    const missing = allPoints.filter((p) => p.territory && !pricedTerritories.has(p.territory));
    console.log(`Setting ${missing.length} territory prices for ${spec.productId}...`);
    const CONCURRENCY = 3;
    for (let i = 0; i < missing.length; i += CONCURRENCY) {
      await Promise.all(
        missing.slice(i, i + CONCURRENCY).map(async (p) => {
          let delayMs = 2000;
          for (let attempt = 1; attempt <= 6; attempt++) {
            const r = await asc('POST', '/v1/subscriptionPrices', {
              data: {
                type: 'subscriptionPrices',
                attributes: { startDate: null, preserveCurrentPrice: false },
                relationships: {
                  subscription: { data: { type: 'subscriptions', id: sub.id } },
                  subscriptionPricePoint: { data: { type: 'subscriptionPricePoints', id: p.id } },
                },
              },
            });
            if (r.status < 400 || r.status === 409) return;
            if ((r.status === 429 || r.status >= 500) && attempt < 6) {
              await new Promise((resolve) => setTimeout(resolve, delayMs));
              delayMs = Math.min(delayMs * 2, 30000);
              continue;
            }
            throw new Error(`set price ${spec.productId} ${p.territory}: ${r.status} ${JSON.stringify(r.json)}`);
          }
        }),
      );
      if (i + CONCURRENCY < missing.length) {
        await new Promise((resolve) => setTimeout(resolve, 200));
      }
    }
  }
}

assertOk(
  'grace period',
  await asc('PATCH', `/v1/subscriptionGracePeriods/${APP_ID}`, {
    data: {
      type: 'subscriptionGracePeriods',
      id: APP_ID,
      attributes: { optIn: true, sandboxOptIn: true, duration: 'SIXTEEN_DAYS', renewalType: 'ALL_RENEWALS' },
    },
  }),
);

assertOk(
  'notifications url',
  await asc('PATCH', `/v1/apps/${APP_ID}`, {
    data: {
      type: 'apps',
      id: APP_ID,
      attributes: {
        subscriptionStatusUrl: NOTIFICATIONS_URL,
        subscriptionStatusUrlVersion: 'V2',
        subscriptionStatusUrlForSandbox: NOTIFICATIONS_URL,
        subscriptionStatusUrlVersionForSandbox: 'V2',
      },
    },
  }),
);

const finalSubs = assertOk('final subs', await asc('GET', `/v1/subscriptionGroups/${group.id}/subscriptions?limit=50`));

// Optional: --review-screenshot <pngPath> uploads the paywall screenshot to every subscription missing one.
const shotFlag = process.argv.indexOf('--review-screenshot');
const shotPath = shotFlag >= 0 ? process.argv[shotFlag + 1] : null;
if (shotPath) {
  const data = readFileSync(shotPath);
  const md5 = createHash('md5').update(data).digest('hex');
  const fileName = basename(shotPath);
  for (const s of finalSubs.data) {
    const existingShot = await asc('GET', `/v1/subscriptions/${s.id}/appStoreReviewScreenshot`);
    if (existingShot.status === 200 && existingShot.json?.data) {
      if (existingShot.json.data.attributes?.sourceFileChecksum === md5) {
        console.log(`  review screenshot already matches for ${s.attributes.productId}`);
        continue;
      }
      await asc('DELETE', `/v1/subscriptionAppStoreReviewScreenshots/${existingShot.json.data.id}`);
    }
    const created = assertOk(
      `reserve screenshot ${s.attributes.productId}`,
      await asc('POST', '/v1/subscriptionAppStoreReviewScreenshots', {
        data: {
          type: 'subscriptionAppStoreReviewScreenshots',
          attributes: { fileName, fileSize: data.length },
          relationships: { subscription: { data: { type: 'subscriptions', id: s.id } } },
        },
      }),
    );
    for (const op of created.data.attributes.uploadOperations) {
      const res = await fetch(op.url, {
        method: op.method,
        body: data.subarray(op.offset, op.offset + op.length),
        headers: Object.fromEntries(op.requestHeaders.map((h) => [h.name, h.value])),
      });
      if (!res.ok) throw new Error(`upload screenshot ${s.attributes.productId}: ${res.status}`);
    }
    assertOk(
      `commit screenshot ${s.attributes.productId}`,
      await asc('PATCH', `/v1/subscriptionAppStoreReviewScreenshots/${created.data.id}`, {
        data: {
          type: 'subscriptionAppStoreReviewScreenshots',
          id: created.data.id,
          attributes: { uploaded: true, sourceFileChecksum: md5 },
        },
      }),
    );
    for (let i = 0; i < 60; i++) {
      const check = assertOk(
        `poll screenshot ${s.attributes.productId}`,
        await asc('GET', `/v1/subscriptionAppStoreReviewScreenshots/${created.data.id}`),
      );
      const st = check.data.attributes.assetDeliveryState?.state;
      if (st === 'COMPLETE') break;
      if (st === 'FAILED') throw new Error(`Apple failed processing screenshot for ${s.attributes.productId}`);
      await new Promise((r) => setTimeout(r, 3000));
    }
    console.log(`  uploaded review screenshot for ${s.attributes.productId}`);
  }
}

const refreshed = assertOk('refreshed subs', await asc('GET', `/v1/subscriptionGroups/${group.id}/subscriptions?limit=50`));
for (const s of refreshed.data) {
  console.log(`${s.attributes.productId}\t${s.id}\t${s.attributes.state}\t${s.attributes.subscriptionPeriod}\tL${s.attributes.groupLevel}`);
}
