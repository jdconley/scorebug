// Makes the end-to-end check's account: signs E2E_EMAIL in through the app's own Google flow (the
// dev entry's stand-in Google) and creates the team. Prints the team.
// node e2e/agent/seed.mjs [baseUrl] [teamName]
import { createHash, randomBytes } from 'node:crypto';

const base = process.argv[2] ?? 'http://127.0.0.1:8787';
const teamName = process.argv[3] ?? 'Coastline 14 Black';
const verifier = randomBytes(32).toString('base64url');
const challenge = createHash('sha256').update(verifier).digest('base64url');

const hop = async (url) => {
  const response = await fetch(url, { redirect: 'manual' });
  if (response.status !== 302) throw new Error(`${url} answered ${response.status}`);
  return response.headers.get('location');
};
const callback = await hop(`${base}/v1/auth/google/start?challenge=${challenge}`);
const toApp = new URL(await hop(callback));
const ticket = toApp.searchParams.get('ticket');
if (!ticket) throw new Error(`sign-in failed: ${toApp}`);
const post = async (path, body, token) => {
  const response = await fetch(`${base}${path}`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: JSON.stringify(body),
  });
  if (!response.ok)
    throw new Error(`${path} answered ${response.status}: ${await response.text()}`);
  return response.json();
};
const { token } = await post('/v1/auth/session', {
  ticket,
  verifier,
  adultAcceptance: true,
  deviceName: 'e2e',
});
const { team } = await post('/v1/teams', { name: teamName }, token);
console.log(JSON.stringify({ team, appToken: token }));
