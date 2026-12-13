// node scripts/setup-stripe.mjs [--live]
// Idempotently creates Scorebug Live's Stripe products and recurring prices using the authenticated
// `stripe` CLI (sandbox by default; pass --live for live mode) and prints the STRIPE_PRICE_* vars.
import { execFileSync } from 'node:child_process';

const live = process.argv.includes('--live');
const modeFlags = live ? ['--live'] : [];

function stripe(args) {
  const out = execFileSync('stripe', [...args, ...modeFlags], { encoding: 'utf8' });
  return JSON.parse(out);
}

const CATALOG = [
  {
    key: 'STRIPE_PRICE_HD_MONTHLY',
    lookupKey: 'scorebug_hd_monthly',
    productName: 'Scorebug Live — Team HD (720p)',
    productDesc:
      '720p HD cloud scoreboard streaming for up to 3 teams (1 live stream at a time). Families watch free.',
    unitAmount: 999,
    interval: 'month',
    planKey: 'hd_monthly',
  },
  {
    key: 'STRIPE_PRICE_HD_YEARLY',
    lookupKey: 'scorebug_hd_yearly',
    productName: 'Scorebug Live — Team HD (720p)',
    productDesc:
      '720p HD cloud scoreboard streaming for up to 3 teams (1 live stream at a time). Families watch free.',
    unitAmount: 6999,
    interval: 'year',
    planKey: 'hd_yearly',
  },
  {
    key: 'STRIPE_PRICE_PRO_MONTHLY',
    lookupKey: 'scorebug_pro_monthly',
    productName: 'Scorebug Live — Team Pro (1080p)',
    productDesc:
      '1080p Full HD cloud scoreboard streaming for up to 3 teams (1 live stream at a time). Families watch free.',
    unitAmount: 1999,
    interval: 'month',
    planKey: 'pro_monthly',
  },
  {
    key: 'STRIPE_PRICE_PRO_YEARLY',
    lookupKey: 'scorebug_pro_yearly',
    productName: 'Scorebug Live — Team Pro (1080p)',
    productDesc:
      '1080p Full HD cloud scoreboard streaming for up to 3 teams (1 live stream at a time). Families watch free.',
    unitAmount: 12999,
    interval: 'year',
    planKey: 'pro_yearly',
  },
  {
    key: 'STRIPE_PRICE_CLUB_HD_5',
    lookupKey: 'scorebug_club_hd_5',
    productName: 'Scorebug Live — Club 5 HD (720p)',
    productDesc:
      '720p HD multi-court streaming for clubs: up to 5 concurrent live streams and 10 teams.',
    unitAmount: 29900,
    interval: 'year',
    planKey: 'club_hd_5',
  },
  {
    key: 'STRIPE_PRICE_CLUB_PRO_5',
    lookupKey: 'scorebug_club_pro_5',
    productName: 'Scorebug Live — Club 5 Pro (1080p)',
    productDesc:
      '1080p Full HD multi-court streaming for clubs: up to 5 concurrent live streams and 10 teams.',
    unitAmount: 49900,
    interval: 'year',
    planKey: 'club_pro_5',
  },
  {
    key: 'STRIPE_PRICE_CLUB_PRO_10',
    lookupKey: 'scorebug_club_pro_10',
    productName: 'Scorebug Live — Club 10 Pro (1080p)',
    productDesc:
      '1080p Full HD multi-court streaming for large clubs: up to 10 concurrent live streams and unlimited teams.',
    unitAmount: 89900,
    interval: 'year',
    planKey: 'club_pro_10',
  },
];

const existingProducts = stripe(['products', 'list', '--limit', '100']).data;
const existingPrices = stripe(['prices', 'list', '--limit', '100']).data;

const productByName = new Map(existingProducts.filter((p) => p.active).map((p) => [p.name, p]));
const priceByLookup = new Map(
  existingPrices.filter((p) => p.active && p.lookup_key).map((p) => [p.lookup_key, p]),
);

const result = {};
for (const item of CATALOG) {
  let price = priceByLookup.get(item.lookupKey);
  if (!price) {
    let product = productByName.get(item.productName);
    if (!product) {
      product = stripe([
        'products',
        'create',
        '--name',
        item.productName,
        '--description',
        item.productDesc,
        '-d',
        `metadata[app]=scorebug`,
      ]);
      productByName.set(item.productName, product);
    }
    price = stripe([
      'prices',
      'create',
      '--product',
      product.id,
      '--currency',
      'usd',
      '--unit-amount',
      String(item.unitAmount),
      '--lookup-key',
      item.lookupKey,
      '-d',
      `recurring[interval]=${item.interval}`,
      '-d',
      `metadata[plan_key]=${item.planKey}`,
    ]);
    priceByLookup.set(item.lookupKey, price);
  }
  result[item.key] = price.id;
}

console.log(`Mode: ${live ? 'LIVE' : 'SANDBOX'}`);
console.log(JSON.stringify(result, null, 2));
