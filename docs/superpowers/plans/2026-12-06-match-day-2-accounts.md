# Match Day Part 2: Accounts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Scorebug works without signing in: first launch mints a hidden, App Attest–protected device
account; Sign in with Apple or Google links an identity to it (or moves the device's teams into the
account that identity already belongs to).

**Architecture:** D1 gains an `identities` table (provider + subject → person); `people.google_sub`
goes and `people.email` becomes nullable. The Worker verifies App Attest attestations itself (CBOR +
DER + WebCrypto against Apple's App Attestation root) and Apple identity tokens against Apple's JWKS.
One `linkIdentity` function serves Apple and Google, with or without a current session. The iPhone
app replaces the sign-in wall with a first-run screen (Create a team · Join a team · Sign in) and a
redesigned account section in Settings.

**Tech Stack:** Cloudflare Workers + Hono + D1 (vitest-pool-workers), WebCrypto; SwiftUI,
DeviceCheck (`DCAppAttestService`), AuthenticationServices (`ASAuthorizationAppleIDProvider`),
XcodeGen; App Store Connect API (`ios/AppStore/asc.mjs`).

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md` — "Accounts", plus the "Who's on the
team" bullet under Model.

## Global Constraints

- Hosted-only, no back-compat shims: server and app change together in one PR; the old app's
  Google-only sign-in keeps working only because the PKCE flow is kept, not by design.
- No forced login (App Store 5.1.1); Sign in with Apple is offered wherever Google sign-in is (4.8).
- Google is needed only to connect YouTube; YouTube stays a per-team channel connection.
- Match join codes stay for a one-off guest scoring a single match (no account).
- Device accounts: `POST /v1/auth/device`, protected by App Attest, verified server-side.
- Apple app ID: `B222J9J7B8.live.scorebug.app` (team `B222J9J7B8`, bundle `live.scorebug.app`).
- Never commit secrets; never print Keychain secrets (pipe them).
- Out of scope: web sign-in (part 7), Home's match area (part 3), recording/Photos/export code (part 1).
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Decisions (builder's calls)

- **Challenge:** `POST /v1/auth/device/challenge` returns a stateless HMAC-signed challenge
  (`<random>.<expMs>.<mac>`, 5 min). `clientDataHash = SHA256(utf8(challenge))`. Replay is blocked
  by `attest_keys.key_id` being unique.
- **Attestation environments:** both `appattest` (production) and `appattestdevelop` AAGUIDs are
  accepted; both are Apple-signed for our app ID. Only the mint is attested (no per-request
  assertions).
- **Simulator:** `DCAppAttestService` is unsupported there. Debug Simulator builds send the
  placeholder `keyId: "simulator"`; only the local dev Worker (`ios/AppUITests/LocalWorker`)
  accepts it, through an injected `DeviceAttestation` that skips verification. Production always
  runs the real verifier.
- **Linking:** one identity per provider per person. Current person has no identities and the
  identity belongs to someone else → merge (move memberships, keeping the higher role; move YouTube
  connections, collapsing a duplicate channel onto the target's; repoint invites' `created_by`;
  delete the device person). Current person already has an identity and the new one belongs to
  someone else → 409 `identity_in_use`. Already has this provider → 409 `provider_linked`.
- **Every successful sign-in or link mints a fresh session** for the resulting person and revokes
  the bearer session it came with; the response is always `{ token, person, serverTime }`.
- **`people.email`** is a contact email: filled from the first verified email an identity brings,
  never overwritten by a later link. Email-bound team invites still require it to match.
- **Names:** device persons start nameless. `PATCH /v1/me { name }` sets one; joining a team asks
  for "Your name" so owners can tell helpers apart. Members without name or email show "Unnamed".
- **Sign-out:** only offered once an identity is linked (a device-only account would strand its
  teams). Signing out revokes the session and mints a fresh device account → first run.
- **Apple token revocation (account deletion, App Review 5.1.1(v)):** when secrets
  `APPLE_SIGN_IN_KEY_ID` + `APPLE_SIGN_IN_KEY` (a Sign in with Apple .p8) are set, the link exchanges
  the authorization code for a refresh token (stored encrypted with `secret-box.ts`) and deletion
  revokes it. Without them, both steps are skipped with a warning. Creating that key needs the
  developer portal (JD).
- **Team invites at Google start:** the `invite` query parameter and `OAuthState.invite` are
  removed; a device account accepts invites directly with `POST /v1/team-invites/accept`.
- **Light/dark:** the app is dark-only (`UIUserInterfaceStyle: Dark`); screenshots are taken with
  the simulator in both appearances to prove that holds.

## Review Focus

1. **Device person with an empty team list signs in to an account that is on the same team** →
   membership collapses to one row with the higher role; no duplicate, no lost ownership.
   (Task 4 `merge keeps the higher role on a shared team`.)
2. **Linking an identity that belongs to a person who already has teams, from a device person who
   owns a team with other members** → the team keeps its other members and gains the target as
   owner. (Task 4 `merge moves an owned team with other members`.)
3. **Replayed attestation** (same keyId/attestation posted twice) → second is 401, only one person.
   (Task 3 `replayed attestation is refused`.)
4. **Apple token for another app or expired, or nonce mismatch** → 401 `apple_token_invalid`, no
   person or identity created. (Task 5 tests.)
5. **Sign-in when the device account could not be made (offline at first launch)** → Sign in still
   works with no bearer; Create/Join retry the device mint first. (Task 8 AppModel tests.)

---

### Task 1: Schema — identities, nullable email, attest keys, identity tickets

**Files:**

- Create: `apps/control-plane/migrations/0005_accounts.sql`
- Modify: `apps/control-plane/src/worker/directory.ts`
- Test: `apps/control-plane/test-worker/accounts.test.ts` (new; Directory-level tests)

**Interfaces:**

- Produces (`directory.ts`):
    - `type Provider = 'apple' | 'google'`
    - `type Person = { id: string; email: string | null; name: string | null; picture: string | null }`
    - `type VerifiedIdentity = { provider: Provider; subject: string; email: string | null; emailVerified: boolean; name: string | null; picture: string | null }`
    - `type LinkedIdentity = { provider: Provider; email: string | null }`
    - `Directory.createDevicePerson(): Promise<Person>`
    - `Directory.identityOwner(provider, subject): Promise<string | null>` (person id)
    - `Directory.identities(personId): Promise<LinkedIdentity[]>`
    - `Directory.addIdentity(personId, identity: VerifiedIdentity, refreshTokenEnc?: string | null): Promise<Person>` (fills null email/name/picture)
    - `Directory.mergeInto(fromId, intoId): Promise<void>` (Task 4 fills in)
    - `Directory.renamePerson(personId, name: string | null): Promise<Person>`
    - `Directory.claimAttestKey(keyId): Promise<boolean>` (false when already used)
    - `Directory.createTicket(identity: VerifiedIdentity, challenge): Promise<string>` / `redeemTicket(ticket, challenge): Promise<VerifiedIdentity | null>`
    - `Directory.appleRefreshTokens(personId): Promise<string[]>` (encrypted values)
    - `upsertPerson` is removed.

Migration (rebuilds `people` and `auth_tickets`; `PRAGMA defer_foreign_keys = on` first):

- `people(id PK, email TEXT, name, picture, created_at, last_seen_at)`, data copied, index on email.
- `identities(provider TEXT NOT NULL CHECK(provider IN ('apple','google')), subject TEXT NOT NULL, person_id TEXT NOT NULL REFERENCES people(id), email TEXT, refresh_token_enc TEXT, created_at INTEGER NOT NULL, PRIMARY KEY(provider, subject), UNIQUE(person_id, provider))`, filled from `people.google_sub`.
- `auth_tickets(ticket_hash PK, challenge, identity TEXT NOT NULL /* JSON VerifiedIdentity */, expires_at, used_at)` (old tickets dropped: 2-minute lifetime).
- `attest_keys(key_id TEXT PRIMARY KEY, created_at INTEGER NOT NULL)`.

- [ ] **Step 1: Write failing tests** in `accounts.test.ts`: `device person has no email or identities`; `addIdentity fills empty fields and never overwrites email`; `identityOwner finds the person`; `claimAttestKey is single use`; `ticket round-trips an identity once`; `migrated Google people keep their identity` (insert a row via the old shape is not possible after migration, so assert `identities` has the `UNIQUE(person_id, provider)` constraint by inserting twice and expecting a throw).
- [ ] **Step 2: Run** `pnpm --filter ./apps/control-plane test:worker -- accounts` → FAIL.
- [ ] **Step 3: Write the migration and Directory methods.** `deletePerson` also deletes the
      person's `identities`, and only deletes email invites when `person.email` is non-null.
      `members()` returns `email: string | null`. `isAdmin` treats a null email as not admin.
- [ ] **Step 4: Fix compile fallout** (`auth-routes.ts` admit, `admin-page.ts`, `team-routes.ts`
      invite accept: a null person email never matches an email-bound invite). Run `pnpm typecheck` →
      PASS; full `test:worker` → only auth tests that depend on Task 6 may fail; note them.
- [ ] **Step 5: Commit** `feat(server): identities table, nullable person email, device persons`.

### Task 2: App Attest verifier

**Files:**

- Create: `apps/control-plane/src/worker/cbor.ts`, `der.ts`, `app-attest.ts`
- Create: `apps/control-plane/test-worker/fake-attest.ts` (test CA + attestation builder)
- Test: `apps/control-plane/test-worker/app-attest.test.ts`

**Interfaces:**

- `decodeCbor(bytes: Uint8Array): unknown` (maps → `Map`, byte strings → `Uint8Array`; definite lengths only)
- `der.ts`: `readTlv`, `parseCertificate(der): { tbs: Uint8Array; signatureAlgorithm: string /* OID */; signature: Uint8Array; spki: Uint8Array; notBefore: number; notAfter: number; extensions: Map<string, Uint8Array> }`
- `app-attest.ts`:
    - `export const APPLE_APP_ATTEST_ROOT: string` (PEM, fingerprint `1C:B9:82:3B:…:C9:32`)
    - `export class AttestationError extends Error { code: string }`
    - `export interface DeviceAttestation { verify(p: { keyId: string /* base64 */; attestation: Uint8Array; clientDataHash: Uint8Array; now: number }): Promise<void> }`
    - `export function appleAttestation(appId: string, rootPem = APPLE_APP_ATTEST_ROOT): DeviceAttestation`

Verification (Apple's "Validating apps that connect to your server", steps 1–9): `fmt ===
'apple-appattest'`; x5c chain leaf → intermediate → root, each signature checked with WebCrypto
(ECDSA P-256/P-384, SHA-256/384; DER signature → raw r‖s), each within its validity; nonce
`SHA256(authData ‖ clientDataHash)` equals the octet string in extension
`1.2.840.113635.100.8.2`; `SHA256(leaf public key point) === keyId`; `authData.rpIdHash ===
SHA256(appId)`; counter `0`; AAGUID `appattestdevelop` or `appattest\0\0\0\0\0\0\0`;
credentialId `=== keyId`.

- [ ] **Step 1: Write `fake-attest.ts`**: `testAttestationCA()` makes a P-384 root and intermediate
      plus `attest({ appId, clientDataHash, aaguid?, counter?, nonce? })` returning
      `{ keyId, attestation }` with a P-256 leaf carrying the nonce extension (minimal DER writer).
- [ ] **Step 2: Write failing tests**: `accepts a valid attestation`; `accepts the development
AAGUID`; refuses (each with its `code`) `wrong app id` (`rp_id`), `wrong challenge` (`nonce`),
      `keyId of another key` (`key_id`), `nonzero counter` (`counter`), `chain from another root`
      (`chain`), `expired leaf` (`chain`), `not CBOR` (`format`); `the Apple root parses and is
self-signed`.
- [ ] **Step 3: Run** → FAIL. **Step 4: Implement.** **Step 5: Run** → PASS.
- [ ] **Step 6: Commit** `feat(server): verify App Attest attestations in the Worker`.

### Task 3: `POST /v1/auth/device` (challenge + mint)

**Files:**

- Modify: `apps/control-plane/src/worker/auth-routes.ts`, `app.ts` (`WorkerDeps.attestation?: DeviceAttestation`, default `appleAttestation(env.APPLE_APP_ID)`), `env.ts` (`APPLE_APP_ID`), `state.ts` (`signChallenge`, `verifyChallenge`), `wrangler.jsonc` (var `APPLE_APP_ID`), `vitest.worker.config.ts`
- Modify: `apps/control-plane/test-worker/helpers.ts` (`harness()` injects the test CA; adds `device(name?)` returning `{ token, personId }`)
- Modify: `ios/AppUITests/LocalWorker/dev-worker.ts` (an attestation that accepts anything), its `wrangler.jsonc` (`APPLE_APP_ID`)
- Test: `apps/control-plane/test-worker/device.test.ts`

**Interfaces:**

- `POST /v1/auth/device/challenge` → `200 { challenge }`
- `POST /v1/auth/device { challenge, keyId, attestation /* base64 */, deviceName? }` → `201 { token, person, serverTime }`; `400 invalid_request`; `401 challenge_invalid | attestation_invalid`.

- [ ] **Step 1: Failing tests**: `mints a person with no identity and a working session` (then
      `GET /v1/me` → `identities: []`, `person.email: null`); `refuses an expired challenge`;
      `refuses a forged challenge`; `replayed attestation is refused` (Review Focus 3: one person);
      `refuses a bad attestation without creating anyone`; `device account can create a team and accept
a link invite`; `an email-bound invite says invite_email_mismatch`.
- [ ] **Step 2–4:** run → FAIL, implement, run → PASS.
- [ ] **Step 5: Commit** `feat(server): App Attest device accounts`.

### Task 4: Linking and merging

**Files:**

- Create: `apps/control-plane/src/worker/link.ts`
- Modify: `directory.ts` (`mergeInto`)
- Test: `apps/control-plane/test-worker/link.test.ts`

**Interfaces:**

- `linkIdentity(c: Context<AppEnv>, current: Person | null, identity: VerifiedIdentity, refreshTokenEnc?: string | null): Promise<{ ok: true; person: Person } | { ok: false; error: 'identity_in_use' | 'provider_linked' }>`
    - unknown identity + current → `addIdentity(current)`; unknown + no current → new person + identity
    - identity owned by current → current
    - owned by Q, current has no identities → `mergeInto(current, Q)` → Q
    - owned by Q, current has identities → `identity_in_use`
    - current already has this provider (different subject) → `provider_linked`
    - With a verified email, joins every live invite bound to it (today's `admit` behaviour).
- `issueSession(c, person, deviceName, previousToken)`: revokes `previousToken` if set, returns `{ token, person, serverTime }`.

`mergeInto(from, into)` is one `db.batch`: memberships upsert with the higher role, then delete
`from`'s; `youtube_connections` move unless `into` has the same channel (then teams pointing at
`from`'s row point at `into`'s, and `from`'s row is deleted); `youtube_grants` and `auth_tickets`
of `from` deleted; `team_invites.created_by` repointed; `from`'s sessions and person deleted.

- [ ] **Step 1: Failing tests** (Directory + `linkIdentity` driven through a small Hono test route
      is unnecessary: call `linkIdentity` with a fake context `{ var: { directory }, env }`):
      `links a new identity to the device person`; `signs in to the existing person and moves the
device teams`; `merge keeps the higher role on a shared team` (Review Focus 1); `merge moves an
owned team with other members` (Review Focus 2); `merge moves YouTube connections and collapses
a duplicate channel`; `identity_in_use when both have identities`; `provider_linked`;
      `verified email accepts email invites`; `no current person creates one`.
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5: Commit** `feat(server): link identities and merge device accounts`.

### Task 5: Sign in with Apple

**Files:**

- Create: `apps/control-plane/src/worker/apple.ts`
- Create: `apps/control-plane/test-worker/fake-apple.ts`
- Modify: `auth-routes.ts`, `app.ts` (`WorkerDeps.apple?: AppleSignIn`), `env.ts` (`APPLE_SIGN_IN_KEY_ID?`, `APPLE_SIGN_IN_KEY?`), `account.ts` (revoke Apple tokens)
- Test: `apps/control-plane/test-worker/apple.test.ts`

**Interfaces:**

- `apple.ts`:
    - `type AppleIdentity = VerifiedIdentity & { provider: 'apple' }`
    - `interface AppleSignIn { verify(identityToken: string, nonce: string, nowMs: number): Promise<AppleIdentity>; exchange(code: string): Promise<string | null> /* refresh token */; revoke(refreshToken: string): Promise<void> }`
    - `appleSignIn(env: Env, fetchKeys = () => fetch('https://appleid.apple.com/auth/keys')): AppleSignIn` — RS256 via `crypto.subtle.importKey('jwk')`, keys cached per isolate for 1 h and refetched once on an unknown `kid`; claims `iss === 'https://appleid.apple.com'`, `aud === bundleId(APPLE_APP_ID)`, `exp` in the future, `nonce === sha256Hex(nonce)`; `email_verified` may be boolean or `"true"`. `exchange`/`revoke` use an ES256 client secret JWT (`iss` team, `sub` bundle, `aud` `https://appleid.apple.com`), and return `null`/no-op when the key secrets are unset.
    - `class AppleSignInError extends Error { code }`
- `POST /v1/auth/apple { identityToken, nonce, authorizationCode?, givenName?, familyName?, deviceName? }`, optional bearer → `200 { token, person, serverTime }`; `401 apple_token_invalid`; `409 identity_in_use | provider_linked`.

- [ ] **Step 1: Failing tests**: unit (`appleSignIn` with a generated RSA key served as JWKS):
      `accepts a valid token`, refuses `other audience`, `expired`, `nonce mismatch`, `bad signature`,
      `unknown kid after refetch`; routes (with `FakeApple`): `device person links Apple and keeps its
teams`, `Apple sign-in with no bearer creates a person`, `second device signs in to the same
person and its teams move` , `the name Apple sends is kept`, `apple_token_invalid creates
nothing`; `account deletion revokes the stored Apple token`.
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5: Commit** `feat(server): Sign in with Apple`.

### Task 6: Google links too; sign-out; `/v1/me`

**Files:**

- Modify: `auth-routes.ts` (callback stores the identity in the ticket; `POST /session` takes an optional bearer and calls `linkIdentity`; `/google/start` drops `invite`), `state.ts` (`OAuthState` loses `invite`), `admin-page.ts` (admin sign-in: `linkIdentity(c, null, identity)` limited to admin emails), `site.ts` (copy: no Google requirement; privacy policy names Apple), existing tests in `auth.test.ts`, `admin.test.ts`, `teams.test.ts`, `account.test.ts`, `site.test.ts`
- `meRoutes`: `GET /v1/me` → `{ person, identities: LinkedIdentity[], teams, serverTime }`; `PATCH /v1/me { name: string | null }` (trimmed, 1–64 or null) → `{ person, serverTime }`.
- Test: `auth.test.ts` additions.

- [ ] **Step 1: Failing tests**: `Google sign-in with a device bearer links Google`; `Google
sign-in for an existing person moves the device teams`; `ticket without bearer signs in`;
      `/session 409 identity_in_use`; `PATCH /v1/me renames`; `GET /v1/me lists identities`;
      `sign-out revokes only this session`.
- [ ] **Step 2–4:** FAIL → implement → PASS; update existing tests for the new shapes.
- [ ] **Step 5: Run everything server-side**: `pnpm typecheck && pnpm test && pnpm --filter ./apps/control-plane test:worker` → PASS.
- [ ] **Step 6: Commit** `feat(server): Google links to the device account; /v1/me identities and name`.

### Task 7: ScorebugCore client

**Files:**

- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/Account.swift`, `AccountClient.swift`
- Test: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/AccountClientTests.swift`

**Interfaces:**

- `Person.email: String?`; `Person.displayName: String?` (name, else email, else nil)
- `enum IdentityProvider: String, Codable { case apple, google }`; `struct LinkedIdentity: Codable, Equatable { provider; email: String? }`
- `Me.identities: [LinkedIdentity]`; `Me.isDeviceOnly: Bool`
- `TeamMember.email: String?`; `displayName` falls back to `"Unnamed"`
- `MatchHTTPClient.deviceChallenge() async throws -> String`
- `createDeviceAccount(challenge:keyId:attestation: Data, deviceName:) async throws -> SignedIn`
- `signInWithApple(_ credential: AppleCredential, nonce: String, deviceName: String, token: String?) async throws -> SignedIn` with `public struct AppleCredential { identityToken: String; authorizationCode: String?; givenName: String?; familyName: String? }`
- `createSession(ticket:verifier:deviceName:token: String?)`; `signInURL(challenge:)` (no invite)
- `renameMe(_ name: String?, token:) async throws -> Person`
- `enum AppleNonce { static func make() -> (raw: String, hashed: String) }` (hex SHA-256)

- [ ] **Step 1: Failing tests**: request shapes for each call (paths, methods, bodies, bearer present or absent), `Me` decoding with null email and identities, nonce hashing matches a known vector.
- [ ] **Step 2–4:** `swift test --package-path ios/Packages/ScorebugCore` FAIL → implement → PASS.
- [ ] **Step 5: Commit** `feat(ios): account client for device accounts, Apple and linking`.

### Task 8: AppModel — device account, first run, linking, sign-out

**Files:**

- Modify: `ios/Sources/Scorebug/Models/AppModel.swift`, `HomeModel.swift` (createTeam ensures an account), `ios/AppModelTests/AppModelTests.swift`, `FakeScorebugServer.swift`
- Create: `ios/Sources/Scorebug/Models/AccountProviders.swift` (protocols only; macOS-testable)

**Interfaces:**

- `@MainActor protocol DeviceAttester { func attest(challenge: String) async throws -> (keyId: String, attestation: Data) }`
- `@MainActor protocol AppleSignInSheet { func signIn(nonce hashed: String) async throws -> AppleCredential }` (throws `SignInBrowserError.cancelled`)
- `AppModel.Route`: `.welcome` replaces `.signIn` (shown when there's no account or `me` says no teams); `.home`, `.filming`, `.scoring` unchanged.
- `AppModel.ensureAccount() async -> Bool` (mints a device account when none; `error` on failure)
- `AppModel.signInWithApple() async`, `signInWithGoogle() async` (replaces `signIn(invite:)`; sends the current token)
- `AppModel.rename(_ name: String) async -> Bool`
- `AppModel.signOut()` → revoke, forget, `ensureAccount()`; `canSignOut: Bool` (`me?.isDeviceOnly == false`)
- `acceptTeamInvite(code:name:)` ensures an account, optionally renames, then accepts.

- [ ] **Step 1: Failing tests** (replace the sign-in-wall tests): `first launch mints a device account and shows welcome`; `attestation failure leaves welcome with an error and sign-in still works without a token` (Review Focus 5); `creating the first team lands on home`; `Apple sign-in sends the device token and keeps the new token`; `Google sign-in sends the device token`; `identity_in_use explains itself`; `sign-out mints a fresh device account`; `sign-out is not offered to a device-only account`; `team invite link joins with the device account`; `delete account forgets it and mints a fresh one`; keep the match-code and mid-match refusal tests.
- [ ] **Step 2–4:** xcodebuild `ScorebugModelTests` FAIL → implement → PASS.
- [ ] **Step 5: Commit** `feat(ios): device accounts, linking and sign-out in AppModel`.

### Task 9: Screens — first run, sign-in sheet, Settings account

**Files:**

- Create: `ios/Sources/Scorebug/UI/WelcomeView.swift` (replaces `SignInView.swift`; keeps `DeveloperServerSheet`, `WebAuthenticationBrowser`, `BrandMark`)
- Create: `ios/Sources/Scorebug/UI/SignInSheet.swift` (Apple + Google, used by Welcome and Settings)
- Create: `ios/Sources/Scorebug/Capture/…` none. Create `ios/Sources/Scorebug/UI/AppleSignIn.swift` (`ASAuthorizationController` implementation) and `ios/Sources/Scorebug/Models/AppAttester.swift` (`DCAppAttestService`; Debug Simulator placeholder)
- Modify: `HomeView.swift` (remove `NoTeamCard`; Settings sheet's account section redesigned; `CreateTeamSheet` reused by Welcome), `RootView.swift` (route + invite confirm copy), `JoinSheet.swift` (team code asks "Your name"), `TeamView.swift` (optional email), `App.swift` (wire providers)
- Modify: `ios/Project.yml` entitlements: `com.apple.developer.applesignin: [Default]`, `com.apple.developer.devicecheck.appattest-environment: production`
- Modify: `ios/AppUITests/ScreenTourTests.swift`, `StoreMediaTests.swift` (start from Welcome → Sign in → Google)

Design (fresh look, dark theme): Welcome = brand mark + "Scorebug" + one-line promise, then a
stacked action group: **Create a team** (primary), **Join a team** (surface), and a quieter
"Already use Scorebug? **Sign in**" row; footnote "No account needed. Scoring one match? Use Join
with the code." Sign-in sheet = why-sign-in line, native Apple button (white), Google button, privacy
line. Settings → Account = a card: avatar initial, name (tap to edit), and either "On this iPhone
only — sign in to keep your teams if you lose it" with Apple/Google buttons, or "Signed in with
Apple · email" rows plus "Add Google/Apple" and Sign out; Delete account last, copy updated to
mention Apple.

- [ ] **Step 1:** Build for Simulator; run the app against the local dev Worker; screenshot
      Welcome, Sign-in sheet, Create team, Join (team code), Settings (device-only and linked) on
      iPhone SE (3rd gen) and iPhone 17 Pro Max, light and dark system appearance.
- [ ] **Step 2:** Iterate until the screens hold up; then `xcodebuild build` (CI flags) → PASS.
- [ ] **Step 3: Commit** `feat(ios): first run without sign-in, Sign in with Apple, account settings`.

### Task 10: App Store capabilities, docs, full verification, PR

**Files:**

- Modify: `ios/README.md` (Simulator device accounts; capabilities), `apps/control-plane/README.md` (Apple secrets), `ios/AppStore/review-notes.txt` (no sign-in needed; Apple sign-in)

- [ ] **Step 1:** ASC API: find bundle ID `live.scorebug.app`
      (`GET /v1/bundleIds?filter[identifier]=live.scorebug.app`), then `POST /v1/bundleIdCapabilities`
      for `APPLE_ID_AUTH` (setting `APPLE_ID_AUTH_APP_CONSENT` = `PRIMARY_APP_CONSENT`) and
      `APP_ATTEST`. Verify with `GET /v1/bundleIds/{id}/bundleIdCapabilities`.
- [ ] **Step 2:** All suites: `pnpm typecheck`, `pnpm test`,
      `pnpm --filter ./apps/control-plane test:worker`, `swift test` (ScorebugCore), ScorebugModelTests
      via xcodebuild, `pnpm -s exec prettier --check .`.
- [ ] **Step 3:** Commit, push, open PR, Auto-fix on, `gh pr checks N --watch --fail-fast`, then
      `gh pr merge N --squash --delete-branch`.
