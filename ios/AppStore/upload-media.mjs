// node ios/AppStore/upload-media.mjs [dir]
// Uploads the store screenshots and app preview in <dir> (default ios/AppStore/screenshots and
// ios/AppStore/preview) to the version in Prepare for Submission, replacing what's there:
//   iphone-N.jpg -> iPhone 6.9" (APP_IPHONE_67)      ipad-N.jpg -> iPad 13" (APP_IPAD_PRO_3GEN_129)
//   watch-N.png  -> Apple Watch Ultra (APP_WATCH_ULTRA)  preview/iphone-preview.mp4 -> IPHONE_67
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { iphone, ipad, watch, preview } from './check-media.mjs';
import { basename } from 'node:path';
import { asc } from './asc.mjs';

const listing = JSON.parse(readFileSync(new URL('./listing.json', import.meta.url), 'utf8'));
const checksum = file => createHash('md5').update(readFileSync(file)).digest('hex');

async function call(method, path, body) {
  const r = await asc(method, path, body);
  if (r.status >= 400) throw new Error(`${method} ${path}: ${r.status} ${JSON.stringify(r.json?.errors)}`);
  return r.json;
}

/** Reserve, upload the parts, then commit with the checksum; waits until Apple has processed it. */
async function upload(type, attributes, relationship, file) {
  const data = readFileSync(file);
  const created = await call('POST', `/v1/${type}`, { data: { type, attributes: { ...attributes,
    fileName: basename(file), fileSize: data.length }, relationships: relationship } });
  for (const op of created.data.attributes.uploadOperations) {
    const res = await fetch(op.url, { method: op.method, body: data.subarray(op.offset, op.offset + op.length),
      headers: Object.fromEntries(op.requestHeaders.map((h) => [h.name, h.value])) });
    if (!res.ok) throw new Error(`upload ${basename(file)}: ${res.status}`);
  }
  const md5 = createHash('md5').update(data).digest('hex');
  await call('PATCH', `/v1/${type}/${created.data.id}`, { data: { type, id: created.data.id,
    attributes: { uploaded: true, sourceFileChecksum: md5 } } });
  for (let i = 0; i < 120; i++) {
    const { assetDeliveryState, videoDeliveryState } =
      (await call('GET', `/v1/${type}/${created.data.id}`)).data.attributes;
    if (assetDeliveryState?.state === 'COMPLETE' && (type !== 'appPreviews' || videoDeliveryState?.state === 'COMPLETE'))
      return console.log(`  ${basename(file)}`);
    if (assetDeliveryState?.state === 'FAILED' || videoDeliveryState?.state === 'FAILED') throw new Error(`${basename(file)}: Apple couldn't process it`);
    await new Promise((r) => setTimeout(r, 5000));
  }
  throw new Error(`${basename(file)} still processing after ten minutes`);
}

const version = (await call('GET', `/v1/apps/${listing.app}/appStoreVersions?filter[appStoreState]=PREPARE_FOR_SUBMISSION&filter[platform]=IOS`)).data[0];
const expected = readFileSync(new URL('../Project.yml', import.meta.url), 'utf8').match(/MARKETING_VERSION: '([^']+)'/)?.[1];
if (!version || version.attributes.versionString !== expected) throw new Error(`Expected draft ${expected}`);
const loc = (await call('GET', `/v1/appStoreVersions/${version.id}/appStoreVersionLocalizations`)).data.find((l) => l.attributes.locale === 'en-US');

async function replaceSet(kind, displayType, files) {
  if (files.length === 0) return;
  const [setType, setKey, itemType] = kind === 'shots'
    ? ['appScreenshotSets', 'screenshotDisplayType', 'appScreenshots']
    : ['appPreviewSets', 'previewType', 'appPreviews'];
  const sets = (await call('GET', `/v1/appStoreVersionLocalizations/${loc.id}/${setType}`)).data;
  let set = sets.find((s) => s.attributes[setKey] === displayType);
  if (set) {
    const items = (await call('GET', `/v1/${setType}/${set.id}/${itemType}`)).data;
    // A retry after an interrupted upload can keep every completed item in order.
    let keep = 0;
    while (keep < items.length && keep < files.length &&
           items[keep].attributes.assetDeliveryState?.state === 'COMPLETE' &&
           items[keep].attributes.sourceFileChecksum === checksum(files[keep])) {
      if (kind === 'previews' && items[keep].attributes.videoDeliveryState?.state !== 'COMPLETE')
        throw new Error(`Check preview processing: ${items[keep].attributes.videoDeliveryState?.state}`);
      keep++;
    }
    for (const item of items.slice(keep)) await call('DELETE', `/v1/${itemType}/${item.id}`);
    files = files.slice(keep);
  } else {
    set = (await call('POST', `/v1/${setType}`, { data: { type: setType, attributes: { [setKey]: displayType },
      relationships: { appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: loc.id } } } } })).data;
  }
  console.log(displayType);
  const relationship = { [kind === 'shots' ? 'appScreenshotSet' : 'appPreviewSet']: { data: { type: setType, id: set.id } } };
  for (const file of files)
    await upload(itemType, kind === 'shots' ? {} : { mimeType: 'video/mp4', previewFrameTimeCode: '00:00:05:00' }, relationship, file);
}

await replaceSet('shots', 'APP_IPHONE_67', iphone);
await replaceSet('shots', 'APP_IPAD_PRO_3GEN_129', ipad);
await replaceSet('shots', 'APP_WATCH_ULTRA', watch);
await replaceSet('previews', 'IPHONE_67', [preview]);
