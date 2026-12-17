// The privacy policy and terms of service. Keep them true to what the code does: when data
// handling changes (what's stored, who processes it, how long it's kept), update these too.
import { html } from 'hono/html';

export const LEGAL_UPDATED = 'December 16, 2026';

const GOOGLE_PRIVACY = 'https://policies.google.com/privacy';
const GOOGLE_PERMISSIONS = 'https://myaccount.google.com/permissions';
const GOOGLE_USER_DATA_POLICY = 'https://developers.google.com/terms/api-services-user-data-policy';
const YOUTUBE_TERMS = 'https://www.youtube.com/t/terms';

export const privacyBody = (contact: string) => html`
  <h1>Privacy policy</h1>
  <p class="muted">Last updated ${LEGAL_UPDATED}</p>
  <p>
    Scorebug Live ("Scorebug") is an app and web service at scorebug.live for streaming volleyball
    with the score on screen. Conley Chaos LLC ("we") runs it. This policy explains what Scorebug
    collects, why, and how to have it removed.
  </p>

  <h2>What we collect</h2>
  <ul>
    <li>
      <strong>Your account.</strong> Scorebug creates a device account after the age and permission
      steps. Apple's App Attest verifies the app. We retain the key ID to prevent reuse. If you sign
      in with Apple or Google, we receive and keep your name, email address, profile picture link,
      and Apple or Google account ID. With Apple, the email can be a private relay address. The name
      you type into Scorebug is kept too.
    </li>
    <li>
      <strong>Age and permissions.</strong> We use an age group to set permissions. Where required
      on supported devices we ask Apple for an age range. Elsewhere we ask you to choose a group. We
      store the account’s age band (13–17 or 18+), acceptance time and, for an approved teen, the
      approving account ID. We don’t request a birth date or identity document. An under-13
      selection stays on this device and stops signup. A parent code works once for 15 minutes. We
      store only a keyed hash, replacing it when a new code is issued and removing used or cancelled
      codes immediately. Our daily cleanup removes expired codes.
    </li>
    <li>
      <strong>Team and match data.</strong> Team names, colors and members, invites you send,
      matches, scores and the names of the devices you use.
    </li>
    <li>
      <strong>Device and stream health.</strong> A random ID for the app installation tells us which
      device is filming or keeping score. We keep the latest camera reports, including video
      quality, network delays, dropped packets and thermal state, to show stream health.
    </li>
    <li>
      <strong>YouTube connection.</strong> When you connect a YouTube channel, we keep the channel's
      ID and name and the OAuth tokens Google issues for it. Refresh tokens are stored encrypted.
    </li>
    <li>
      <strong>Subscriptions.</strong> If you purchase an optional Team Streaming or Club plan
      through Apple or on the web through Stripe, we store verified subscription and customer
      identifiers, plan tier, subscription status, and renewal or expiration dates to provide
      streaming access. We do not receive or store your payment card details—payment processing is
      handled by Apple or Stripe.
    </li>
    <li>
      <strong>Safety reports.</strong> A report through the team page records the team, reason and
      time. It does not ask for the viewer’s name, email or footage. We clear reports after review
      or team deletion. Our daily cleanup removes reports older than 30 days. If you email us, we
      receive your address and whatever details you include to respond to your request.
    </li>
    <li>
      <strong>Service logs.</strong> Cloudflare, which hosts Scorebug, processes your IP address to
      deliver and protect the service. Our request and error logs are kept for a few days.
    </li>
  </ul>
  <p>
    We don't use advertising or analytics trackers, and the website sets no tracking cookies. The
    app keeps a sign-in token on your device.
  </p>

  <h2>How we use YouTube</h2>
  <p>
    Scorebug uses YouTube API Services. With your permission, it uses the YouTube Data API to see
    the channels on your Google account, and to create, update and end live broadcasts and live
    streams on the channel you pick, so your matches go live there. It doesn't read your other
    videos, comments or watch history, and it doesn't post anything except the broadcasts you start.
  </p>
  <p>
    By using Scorebug's YouTube features you agree to the
    <a href="${YOUTUBE_TERMS}">YouTube Terms of Service</a>. Google's use of your data is covered by
    the <a href="${GOOGLE_PRIVACY}">Google Privacy Policy</a>.
  </p>
  <p>
    Scorebug's use and transfer of information received from Google APIs adheres to the
    <a href="${GOOGLE_USER_DATA_POLICY}">Google API Services User Data Policy</a>, including the
    Limited Use requirements.
  </p>

  <h2>Video and team pages</h2>
  <p>
    When you stream, the video and microphone audio go to Cloudflare. Scorebug adds the scoreboard
    and sends the stream to your team's unlisted watch page at scorebug.live. Cloudflare makes
    temporary recordings for playback. We automatically request deletion after the stream ends and
    retry if a recording is still processing. If you connect a YouTube channel, the stream is also
    broadcast publicly there. YouTube keeps that broadcast according to your channel settings.
  </p>
  <p>
    The clean match recordings saved to Photos are separate. Scorebug uses Photos access to save,
    find, play, share or delete those recordings at your request.
  </p>
  <p>
    Each team has an unlisted watch page (marked <code>noindex</code> so search engines don't list
    it). Anyone you share the link with can see the team's name, colors, match schedule, scores and
    live stream.
  </p>
  <p>
    When a teammate opens the camera preview on a scoring iPhone or Apple Watch, the camera iPhone
    sends small preview snapshots through Scorebug. Those frames stay in memory for a few seconds
    only and are never stored.
  </p>

  <h2>Sharing</h2>
  <p>
    We don't sell your data or share it for advertising. We use Cloudflare for hosting and video,
    Apple for app verification, sign-in and App Store billing, Stripe for web billing, and Google
    for sign-in and YouTube. If you authorize an AI agent, it can see teams and matches or manage
    upcoming matches according to the permissions you grant. The agent provider's privacy policy
    applies to the data you share with it. Team members see names, team roles and match details.
    Adult members can see other adults’ email addresses. Teen email addresses are hidden from the
    team roster. A parent can see the name and approval time of each account they authorized. We'd
    disclose data if the law required it.
  </p>

  <h2>Removing access and deleting your data</h2>
  <ul>
    <li>
      Delete your Scorebug account right away in the app (Settings, then
      <strong>Delete account</strong>) or on the web at
      <a href="/account/delete">scorebug.live/account/delete</a> by signing in with Apple or Google.
      We delete your account immediately, sign you out on every device, revoke and delete your
      YouTube connections and Sign in with Apple's access, disconnect any AI agents, and stop any
      match streaming to your channel. Teams only you are on are deleted with their matches; on
      teams with other people you're removed, and if you were the only owner, the longest-standing
      eligible adult becomes owner. Without a successor, the team pauses. Deleting an approving
      adult account withdraws its permissions. Teen accounts remain available for deletion.
      Recordings on your iPhone stay there until you delete them. Deleting your Scorebug account
      unlinks any subscription record from your account; to stop auto-renewal, cancel in Apple
      Subscriptions or at <a href="/billing">scorebug.live/billing</a> for web plans.
    </li>
    <li>
      Remove Scorebug's access to your Google account and YouTube channel at any time at
      <a href="${GOOGLE_PERMISSIONS}">myaccount.google.com/permissions</a>. Scorebug then can't
      reach your channel, and our daily cleanup detects revoked grants and deletes all stored
      YouTube authorized data automatically within 24 hours (and always within 7 calendar days).
      Stop using Sign in with Apple for Scorebug in your iPhone's Settings, under your name, then
      Sign in with Apple.
    </li>
    <li>
      Need help deleting a device-only account without the iPhone? Email
      <a href="mailto:${contact}">${contact}</a>, and we complete any manual deletion request as
      soon as possible and within 7 calendar days, and confirm by email.
    </li>
  </ul>

  <h2>Children</h2>
  <p>
    The app is for people aged 13 and up. A teen needs approval from a signed-in parent or legal
    guardian before joining or scoring. Use Settings → Parent permissions to withdraw access. This
    removes the guardian link and stops further team and scoring requests. It does not delete
    existing scores or the account. We keep the age band and acceptance time until account deletion.
    A teen can delete the account even after permission is withdrawn.
  </p>
  <p>
    We don’t direct the service to children under 13 or knowingly accept accounts from them. They
    may watch with a parent or guardian on the web without an account. Viewing still involves the
    hosting services and logs described above. An embedded YouTube player may exchange device and
    playback information with Google. Players of any age may appear in video or audio provided by an
    adult. See the <a href="/terms">filming rules</a>. To report an underage account or request
    removal of a child’s information, email <a href="mailto:${contact}">${contact}</a> with the team
    link and time, without footage. We’ll review the report and remove any confirmed under-13
    account.
  </p>

  <h2>Security and changes</h2>
  <p>
    Data is encrypted in transit, and sign-in tokens are stored only as hashes. If this policy
    changes, we'll post the new version on this page and update the date above.
  </p>

  <h2>Contact</h2>
  <p>Conley Chaos LLC · <a href="mailto:${contact}">${contact}</a></p>
`;

export const termsBody = (contact: string) => html`
  <h1>Terms of service</h1>
  <p class="muted">Last updated ${LEGAL_UPDATED}</p>
  <p>
    These terms cover the Scorebug Live app ("Scorebug") and the service at scorebug.live, run by
    Conley Chaos LLC ("we"). By using Scorebug you agree to them. Scorebug's source code is
    <a href="https://github.com/jdconley/scorebug">open under the MIT license</a>; these terms are
    about the hosted service.
  </p>

  <h2>Free features and Team Streaming subscriptions</h2>
  <p>
    Scoring, team schedules, local match recording to Photos, and watching shared team links in a
    browser are free. Every team also includes one free trial stream. Ongoing live streaming
    requires an optional auto-renewing Team Streaming subscription—HD (720p) or Pro (1080p) billed
    monthly or yearly through Apple’s App Store or online at
    <a href="/pricing">scorebug.live/pricing</a>, or an annual multi-court Club Pack billed online
    through Stripe.
  </p>
  <p>
    For App Store purchases, payment is charged to your Apple Account at confirmation of purchase,
    renews automatically unless cancelled at least 24 hours before the end of the current period,
    and is managed or refunded by Apple in Apple Subscriptions under App Store terms. For web
    purchases billed via Stripe, subscriptions renew automatically at the end of each billing period
    until cancelled at <a href="/billing">scorebug.live/billing</a>; cancellations take effect at
    the end of the current paid period.
  </p>
  <p>
    Scorebug may change, break, or stop at any time, including in the middle of a match. It's
    provided "as is" and "as available", without warranties of any kind, express or implied,
    including fitness for a particular purpose. Don't rely on it for anything you can't afford to
    miss.
  </p>

  <h2 id="age">Age and permission</h2>
  <p>
    You must be at least 13 to use the app or have a Scorebug account, including a device account or
    an account used only to score with a match code. Give accurate age information. Do not share
    your account, impersonate a guardian or bypass permission checks. Apple or Google sign-in is
    optional for scorers.
  </p>
  <p>
    If you are 13–17, a parent or legal guardian aged 18 or older must approve your account, agree
    to these terms for you and supervise your use. With permission you may join a team, see its
    matches and video, and keep score on a phone, tablet or paired Apple Watch. A parent or guardian
    who issues a permission code confirms their authority, accepts these responsibilities and agrees
    to the data use described in our <a href="/privacy">privacy policy</a>. Share the code only with
    your teen. Permission can be withdrawn in Settings → Parent permissions.
  </p>
  <p>
    You must be at least 18 to create, own or manage a team, edit schedules, invite scorers, operate
    the camera, record, start or manage a live stream, connect YouTube or authorize an AI agent.
    Team owners are responsible for who they invite. You are responsible for your account.
  </p>
  <p>
    People of any age may watch shared team links in a browser without an account. Children under 13
    must watch with a parent or legal guardian. A player appearing in an adult’s broadcast does not
    need an account.
  </p>

  <h2>Your right to stream</h2>
  <p>
    You're responsible for having the right to film and stream what you point Scorebug at. That
    includes following the rules of the gym, venue, league or tournament, getting consent from
    parents or guardians where it's needed to show minors, and respecting anyone who asks not to be
    filmed. Obtain all required permissions for both teams before you record or share video or
    audio. Stop filming if permission is withdrawn. Never film private spaces or include children’s
    contact details or other sensitive information in team names or schedules. You're responsible
    for everything you stream, including music or other content in it.
  </p>

  <h2>YouTube</h2>
  <p>
    Anyone with your team link can see its schedule, scores and live stream. If you connect a
    YouTube channel, streams also appear publicly there. When you use Scorebug with YouTube you
    agree to the <a href="${YOUTUBE_TERMS}">YouTube Terms of Service</a> and are responsible for
    your channel's settings, such as audience and visibility. Follow
    <a href="https://support.google.com/youtube/answer/2853834">YouTube’s rules for minors</a>.
    YouTube may restrict streams featuring children under 16 without an adult visibly present. If
    you cannot meet those rules, disconnect YouTube before going live. See the
    <a href="/privacy">privacy policy</a> for how Scorebug uses YouTube.
  </p>

  <h2>Acceptable use</h2>
  <p>Don't use Scorebug to:</p>
  <ul>
    <li>break the law or anyone else's rights;</li>
    <li>stream content that harasses, sexualizes or endangers anyone, especially minors;</li>
    <li>
      interfere with the service, get around its limits, or access teams, matches or accounts that
      aren't yours.
    </li>
  </ul>

  <h2>Reporting a concern</h2>
  <p>
    Use the flag in the player or Report a concern on the team’s watch page. For an urgent takedown
    or to report an account, email <a href="mailto:${contact}">${contact}</a> with the team link and
    time. Do not send footage of children. We may hide a team page, stop a broadcast or suspend an
    account while we review the report. Contact us to request a review. If someone is in immediate
    danger, contact local emergency services.
  </p>

  <h2>Ending access</h2>
  <p>
    You can stop using Scorebug at any time and ask us to delete your data. We can suspend or end
    your access at any time, for example for breaking these terms, or by ending the service.
  </p>

  <h2>Liability</h2>
  <p>
    To the fullest extent the law allows, Conley Chaos LLC isn't liable for indirect, incidental or
    consequential damages, or for lost streams, recordings or data, and our total liability for any
    claim about Scorebug is limited to US $50.
  </p>

  <h2>Changes</h2>
  <p>
    We may update these terms. We'll post the new version on this page and change the date above.
    Using Scorebug after a change means you accept it.
  </p>

  <h2>Contact</h2>
  <p>Conley Chaos LLC · <a href="mailto:${contact}">${contact}</a></p>
`;
