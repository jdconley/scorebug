# Scorebug Live field test

A real tournament day with the hosted app, end to end. Go in order: each part depends on the one
before. Write down anything odd with the time it happened, so it can be matched to the Worker logs
in the Cloudflare dashboard.

You need the camera iPhone on a tripod, its paired Apple Watch, and a second phone for scoring
(a team member). A third phone helps for the take-over check.

## Age and safety checks on test devices

- [ ] Confirm a new under-13 user sees the browser viewing instructions without account signup.
      Test mandatory Apple age sharing with appropriate sandbox accounts. Check refusal and retry.
- [ ] Use an adult account for the camera and team owner steps below. Sign in to the guardian
      account and open Settings → Parent permissions. Test expired, cancelled and reused codes.
- [ ] Approve a teen test account on a separate phone. Join by team invite and by match code.
      Verify phone and Watch scoring and the absence of camera, start stream and admin controls.
- [ ] Withdraw permission mid-match. Check that scores no longer sync, access closes on refresh,
      and the teen can still delete the account. Try reapproval with a new code.
- [ ] On a test team, report a stream from the player and watch page. Have an admin pause the
      team and verify playback stops. Test suspension, restoration and report resolution.

## 1. At home, the day before

- [ ] Camera iPhone: install **Scorebug Live** from TestFlight. Install it on the Watch too, from the
      Watch app on the iPhone if it doesn't appear by itself.
- [ ] **Create a team**, or open the invite link from your team owner. Settings: set the name
      teammates see (the camera shows on other phones as "<name>'s iPhone").
- [ ] Start with a test team without a YouTube channel. Anyone with the watch link can see
      the stream. Film a test scene you have permission to share.
- [ ] Second phone: install Scorebug Live and join the team (**Invite people** → share the link, then
      open it and join).
- [ ] Free space: Home → **Recordings**. Leave about 10 GB per hour of 1080p.

## 2. Dry run at home, 15 minutes

**Schedule**

- [ ] Home → **Add match**. Team 1 is your team; type Team 2's name and check the short name fills
      in. **Add time**, a court and a tournament, **Best of 3** and the **Bar** scoreboard. **Add to
      schedule**. Add two more, one with no time.
- [ ] The matches list under **Today** in time order, untimed last; **Reorder** drags the untimed
      ones. Swipe one to **Edit**, change the court, **Save changes**.
- [ ] Use the share button beside the team’s watch link. Open it in a browser on another
      device and check the schedule without signing in.
- [ ] Tap **Start stream** as an adult team member. Check that the stream goes live, the card shows
      an end time and the watch page shows the next match during the break.

**Camera phone**

- [ ] Home → **Camera**. The screen turns landscape; close the how-it-works loop. Nothing records
      yet. Try the lenses, a pinch, tap to focus, hold to lock, and the format chip.
- [ ] Press the shutter. Look for REC, then LIVE once the stream has this camera. Check the
      stream health and confirm the second phone lists this phone as the camera.
- [ ] Between matches the bottom shows the next match with **Start match**. Leave it for the
      scorer.

**Scorer**

- [ ] Second phone: Home → **Score**. The picker shows the next match with **Start match**; tap
      it. The watch page switches from the break screen to the camera and scoreboard.
- [ ] Tap each half to score. Check that the stream follows and **Undo** removes the last
      point. Note the delay and the stream health.
- [ ] Bring a set to set point. "… wins set 1?" appears: tap **Keep playing** once, then score and
      **End set**. "Teams switching sides?" → **Yes, switch**; the halves swap.
- [ ] Watch (on the camera iPhone): the teams and score in the same left/right order. Tap to score,
      long-press to undo.
- [ ] **•••** → **End match**. The final shows; **Done** moves on to the next match.
- [ ] Start the next match while another is still going: "End Eagles vs Hawks first?" → **End
      it**.

**Rollover**

- [ ] When the match on air ends, the camera phone keeps filming and shows "Saved to Photos:
      Eagles vs Hawks". Photos has that match as its own video, named like
      `2026-12-06 0855 Eagles vs Hawks.mp4`; the next file starts with no gap.
- [ ] Recordings lists each match **In Photos**. Play one.

**Take-over**

- [ ] Third phone (or the second): Home → **Camera**. It asks "<name>'s iPhone is the camera. Take
      over?". **Cancel** stays on Home. Again, **Take over** switches the stream to this phone. The
      first phone reads "Streaming moved to …" with **Take over**, still REC.
- [ ] On the first phone tap **Take over** to bring it back. Stop the shutter on the other phone;
      its video goes to Photos.

**End stream (owner)**

- [ ] Home → tap the stream card → **End stream** → confirm. The stream ends. The card reads
      **Start stream** again. Matches and scores stay.
- [ ] Stop the camera phone's shutter. The last video goes to Photos, named after the last match on
      air, or "<Team> warmup" if none was.

**Optional YouTube broadcast**

- [ ] On a team authorized for public broadcasting, have the owner open Team →
      **Connect a YouTube channel**. Complete Google consent with a live-enabled channel.
- [ ] Repeat the streaming test with a public test scene. Verify the picture and score
      on both the original watch link and YouTube. End the stream and verify both stop.
      Disconnect the test channel before filming anything that should stay off YouTube.

## 3. At the gym

**Network**

- [ ] Note the uplink: gym Wi-Fi, or cellular (and how many bars).
- [ ] Watch the camera's health for the first 5 minutes (`Good · 1080p`, or a lower rung) and on
      the scorer's status line.
- [ ] Network drop: Airplane mode on the camera phone for about 20 seconds, then off. The
      recording keeps going. Check the break screen and automatic recovery on the watch page.

**The day**, from the schedule

- [ ] Add the day's matches in the morning. **Start stream** once, before the first match.
- [ ] Each match: Start match on the scorer, score it, End match. The camera phone rolls over to a
      new file each time; the same watch link works all day.
- [ ] Between matches the watch page shows the next-match card. Try **Show camera between matches** (the
      stream card's details, owner) once.
- [ ] Score at least one set from the Watch only.
- [ ] Note the camera phone's temperature, battery at the start and end, and whether it was
      plugged in. Within 30 minutes of the 14-hour cap, the card warns; **Add 2 hours** (owner).

**After the day**

- [ ] Tap **End stream**. Check the final scores on the watch page. If you used YouTube,
      verify that the broadcast ended there too.
- [ ] Photos: one video per match, each named after its match, covering it whole.
- [ ] Optional: a match at 4K 60, to check heat.

## 4. Report back

For anything that went wrong, note the time, the screen, what you expected, and a screenshot. Also
note which of these needed explaining or felt slow:

- the schedule and the match editor
- starting the stream and sharing the link
- the camera phone and the take-over question
- Start match and the set-point prompt
- the Watch
