# Scorebug field test

A real tournament day with the hosted app, end to end. Go in order: each part depends on the one
before. Write down anything odd with the time it happened, so it can be matched to the Worker logs
in the Cloudflare dashboard.

You need the camera iPhone on a tripod, its paired Apple Watch, and a second phone for scoring
(a team member). A third phone helps for the take-over check.

## 1. At home, the day before

- [ ] Camera iPhone: install **Scorebug** from TestFlight. Install it on the Watch too, from the
      Watch app on the iPhone if it doesn't appear by itself.
- [ ] **Create a team**, or open the invite link from your team owner. Settings: set the name
      teammates see (the camera shows on other phones as "<name>'s iPhone").
- [ ] YouTube (team owner): Team → **Connect a YouTube channel** and finish Google's consent. If it
      says the channel can't stream yet, wait out YouTube's 24 hours and tap **Check again**.
- [ ] Second phone: install Scorebug and join the team (**Invite people** → share the link, then
      open it and join).
- [ ] Free space: Home → **Recordings**. Leave about 10 GB per hour of 1080p.

## 2. Dry run at home, 15 minutes

**Schedule**

- [ ] Home → **Add match**. Team 1 is your team; type Team 2's name and check the short name fills
      in. **Add time**, a court and a tournament, **Best of 3** and the **Bar** scorebug. **Add to
      schedule**. Add two more, one with no time.
- [ ] The matches list under **Today** in time order, untimed last; **Reorder** drags the untimed
      ones. Swipe one to **Edit**, change the court, **Save changes**.
- [ ] **Start stream** (any member). The card reads Starting…, then LIVE with its health
      (`Good · 1080p`) and `Ends <time>`. **Share** sends the YouTube link; open it on another
      device. Before a camera connects, it shows the break screen with the next match.

**Camera phone**

- [ ] Home → **Camera**. The screen turns landscape; close the how-it-works loop. Nothing records
      yet. Try the lenses, a pinch, tap to focus, hold to lock, and the format chip.
- [ ] Press the shutter. REC, then LIVE once the stream has this camera; the YouTube page shows the
      picture within a few seconds. The second phone's Home shows this phone as the camera.
- [ ] Between matches the bottom shows the next match with **Start match**. Leave it for the
      scorer.

**Scorer**

- [ ] Second phone: Home → **Score**. The picker shows the next match with **Start match**; tap
      it. The match goes on air: YouTube swaps the break screen for the camera and the scorebug.
- [ ] Tap each half to score. YouTube follows about 3 seconds later. **Undo** removes the last
      point. The status at the top reads `Live · Good`.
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
      over?". **Cancel** stays on Home. Again, **Take over**: YouTube switches to this phone, and the
      first phone reads "Streaming moved to …" with **Take over**, still REC.
- [ ] On the first phone tap **Take over** to bring it back. Stop the shutter on the other phone;
      its video goes to Photos.

**End stream (owner)**

- [ ] Home → tap the stream card → **End stream** → confirm. YouTube goes off air; the card reads
      **Start stream** again. Matches and scores stay.
- [ ] Stop the camera phone's shutter. The last video goes to Photos, named after the last match on
      air, or "<Team> warmup" if none was.

## 3. At the gym

**Network**

- [ ] Note the uplink: gym Wi-Fi, or cellular (and how many bars).
- [ ] Watch the camera's health for the first 5 minutes (`Good · 1080p`, or a lower rung) and on
      the scorer's status line.
- [ ] Network drop: Airplane mode on the camera phone for about 20 seconds, then off. The
      recording keeps going. YouTube shows the break screen and comes back by itself.

**The day**, from the schedule

- [ ] Add the day's matches in the morning. **Start stream** once, before the first match.
- [ ] Each match: Start match on the scorer, score it, End match. The camera phone rolls over to a
      new file each time; the YouTube page stays one broadcast all day.
- [ ] Between matches: YouTube shows the next-match card. Try **Show camera between matches** (the
      stream card's details, owner) once.
- [ ] Score at least one set from the Watch only.
- [ ] Note the camera phone's temperature, battery at the start and end, and whether it was
      plugged in. Within 30 minutes of the 14-hour cap, the card warns; **Add 2 hours** (owner).

**After the day**

- [ ] **End stream**. On YouTube: one video for the day, the scorebug right for each match, the
      next-match card between them, and the right final scores.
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
