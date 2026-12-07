// The team page's script (scorebug.live/<slug> and /<slug>/player). Plain ES2020, no build.
// It starts from #stage's data-* attributes, then polls /<slug>/now every 15 s while the page is
// visible: it always swaps the status and the sections, and rebuilds the stage only when the
// stream goes live or off, or the player changes. The page never reloads.
(() => {
  'use strict';
  const POLL_MS = 15000;
  const RETRY_MS = 4000;
  // Embedding refused (removed, private, or not allowed): play our own HLS instead.
  const EMBED_ERRORS = [100, 101, 150, 153];
  const FORCE_HLS = 'scorebug.forceHls';
  const NOW_TIMEOUT_MS = 10000;
  const CANT_PLAY = "Can't play the stream here. Try another browser.";

  const page = document.getElementById('page');
  const stage = document.getElementById('stage');
  const status = document.getElementById('status');
  const below = document.getElementById('below');
  const alt = document.getElementById('alt');
  if (!stage) return;
  const nowUrl = location.pathname.replace(/\/player$/, '') + '/now';

  const data = stage.dataset;
  let current = {
    live: data.live === 'true',
    player:
      data.live === 'true'
        ? { youtube: data.youtube || null, hls: data.hls || null, poster: data.poster || null }
        : null,
  };
  // The stage as built: which player and source, and how to take it down.
  let built = data.live === 'true' ? null : 'off|';
  let teardown = () => {};
  /** Markup as the browser serializes it, so the server's card compares equal to the page's. */
  const normalized = (markup) => {
    const template = document.createElement('template');
    template.innerHTML = markup.trim();
    return template.innerHTML;
  };
  // The off-air card as last shown: the server rendered the first one.
  let lastOff = data.live === 'true' ? null : normalized(stage.innerHTML);
  let lastBelow = null;
  let failedYouTube = null;

  const forcedHls = () => {
    try {
      return sessionStorage.getItem(FORCE_HLS) === '1';
    } catch {
      return false;
    }
  };

  /** 'youtube', 'hls' or 'off', and the source it plays. */
  function choose(player) {
    if (!player) return { kind: 'off', src: '' };
    const youtubeOk = player.youtube && player.youtube !== failedYouTube;
    if (youtubeOk && !(player.hls && forcedHls())) return { kind: 'youtube', src: player.youtube };
    if (player.hls) return { kind: 'hls', src: player.hls };
    return { kind: 'none', src: player.poster || '' };
  }

  function render(state, offHtml) {
    const next = choose(state.player);
    const key = next.kind + '|' + next.src;
    if (key === built) {
      if (next.kind === 'off' && offHtml != null && normalized(offHtml) !== lastOff) {
        stage.innerHTML = offHtml;
        lastOff = normalized(offHtml);
      }
      return;
    }
    teardown();
    teardown = () => {};
    built = key;
    if (alt) alt.hidden = !(next.kind === 'youtube' && state.player.hls);
    if (next.kind === 'youtube') teardown = youtube(state.player);
    else if (next.kind === 'hls') teardown = hls(state.player);
    else if (next.kind === 'none') unplayable(state.player.poster);
    else if (offHtml != null) {
      stage.innerHTML = offHtml;
      lastOff = normalized(offHtml);
    }
  }

  function posterImage(src) {
    const img = document.createElement('img');
    img.className = 'poster';
    img.alt = '';
    if (src) img.src = src;
    return img;
  }

  /** Nothing here can play the stream: the poster, if any, under a line saying so. */
  function unplayable(poster) {
    const card = document.createElement('div');
    card.className = 'off cant';
    const net = document.createElement('div');
    net.className = 'net';
    const line = document.createElement('p');
    line.textContent = CANT_PLAY;
    card.append(net, line);
    stage.replaceChildren(...(poster ? [posterImage(poster)] : []), card);
  }

  // ----------------------------------------------------------------- YouTube

  let youtubeApi = null;
  function loadYouTube() {
    if (youtubeApi) return youtubeApi;
    youtubeApi = new Promise((resolve, reject) => {
      const previous = window.onYouTubeIframeAPIReady;
      window.onYouTubeIframeAPIReady = () => {
        if (typeof previous === 'function') previous();
        resolve(window.YT);
      };
      const script = document.createElement('script');
      script.src = 'https://www.youtube.com/iframe_api';
      script.async = true;
      script.onerror = () => {
        youtubeApi = null;
        reject(new Error('youtube_api_unavailable'));
      };
      document.head.appendChild(script);
    });
    return youtubeApi;
  }

  function youtube(player) {
    let alive = true;
    let embed = null;
    // The embed can't play: our HLS when there is one, else say so.
    const fallBack = () => {
      if (!alive) return;
      if (!player.hls) return unplayable(player.poster);
      failedYouTube = player.youtube;
      render(current, null);
    };
    const host = document.createElement('div');
    stage.replaceChildren(host);
    loadYouTube().then((YT) => {
      if (!alive) return;
      try {
        embed = new YT.Player(host, {
          host: 'https://www.youtube-nocookie.com',
          videoId: player.youtube,
          width: '100%',
          height: '100%',
          playerVars: { autoplay: 1, mute: 1, playsinline: 1, rel: 0 },
          events: {
            onError: (event) => {
              if (EMBED_ERRORS.includes(event.data)) fallBack();
            },
          },
        });
      } catch {
        // A malformed video ID throws "Invalid video id" right here.
        fallBack();
      }
    }, fallBack);
    return () => {
      alive = false;
      try {
        if (embed && typeof embed.destroy === 'function') embed.destroy();
      } catch {
        // Already gone.
      }
      stage.replaceChildren();
    };
  }

  // --------------------------------------------------------------------- HLS

  let hlsJs = null;
  function loadHlsJs() {
    if (hlsJs) return hlsJs;
    hlsJs = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = '/vendor/hls.light.min.js';
      script.onload = () => resolve(window.Hls);
      script.onerror = () => {
        hlsJs = null;
        reject(new Error('hls_unavailable'));
      };
      document.head.appendChild(script);
    });
    return hlsJs;
  }

  function hls(player) {
    let alive = true;
    let instance = null;
    let timer = 0;
    const video = document.createElement('video');
    video.controls = true;
    video.autoplay = true;
    video.muted = true;
    video.playsInline = true;
    video.setAttribute('playsinline', '');
    if (player.poster) video.poster = player.poster;
    stage.replaceChildren(video);
    // Just after the stream starts the manifest is still empty (204): try again shortly.
    const retry = (again) => {
      clearTimeout(timer);
      timer = setTimeout(() => alive && again(), RETRY_MS);
    };

    if (video.canPlayType('application/vnd.apple.mpegurl')) {
      const play = () => {
        video.src = player.hls;
        video.play().catch(() => {});
      };
      video.addEventListener('error', () => retry(play));
      play();
    } else {
      const start = (Hls) => {
        if (!alive) return;
        // Neither native HLS nor Media Source Extensions.
        if (!Hls || !Hls.isSupported()) return unplayable(player.poster);
        instance = new Hls();
        instance.on(Hls.Events.ERROR, (_event, error) => {
          if (!error.fatal) return;
          instance.destroy();
          instance = null;
          retry(() => start(Hls));
        });
        instance.on(Hls.Events.MANIFEST_PARSED, () => video.play().catch(() => {}));
        instance.loadSource(player.hls);
        instance.attachMedia(video);
      };
      loadHlsJs().then(start, () => alive && unplayable(player.poster));
    }
    return () => {
      alive = false;
      clearTimeout(timer);
      if (instance) instance.destroy();
      video.removeAttribute('src');
      video.load();
      stage.replaceChildren();
    };
  }

  // -------------------------------------------------------------------- poll

  function apply(state) {
    current = state;
    if (page) page.classList.toggle('live', state.live);
    if (status) status.textContent = state.status;
    if (below && state.below !== lastBelow) {
      below.innerHTML = state.below;
      lastBelow = state.below;
    }
    render(state, state.stage);
  }

  let polling = false;
  async function poll() {
    if (polling) return;
    polling = true;
    try {
      // A stalled request gives up, so the next poll can run.
      const signal =
        typeof AbortSignal.timeout === 'function' ? AbortSignal.timeout(NOW_TIMEOUT_MS) : undefined;
      const response = await fetch(nowUrl, { cache: 'no-store', signal });
      if (response.ok) apply(await response.json());
    } catch {
      // Offline for a moment: the next poll tries again.
    } finally {
      polling = false;
    }
  }

  let interval = 0;
  function schedule() {
    clearInterval(interval);
    if (document.visibilityState === 'visible') interval = setInterval(poll, POLL_MS);
  }
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') poll();
    schedule();
  });
  schedule();
  render(current, null);

  // ------------------------------------------------------------ the controls

  if (alt)
    alt.querySelector('button').addEventListener('click', () => {
      try {
        sessionStorage.setItem(FORCE_HLS, '1');
      } catch {
        // Private mode without storage: this page view still switches.
        failedYouTube = current.player && current.player.youtube;
      }
      render(current, null);
    });

  const toast = document.getElementById('toast');
  let toastTimer = 0;
  /** No share sheet and no clipboard: show the link, selected, to copy by hand. */
  function showLink(url) {
    if (!toast) return;
    const link = document.createElement('b');
    link.textContent = url;
    toast.replaceChildren('Copy this link: ', link);
    toast.hidden = false;
    const range = document.createRange();
    range.selectNodeContents(link);
    const selection = window.getSelection();
    if (selection) {
      selection.removeAllRanges();
      selection.addRange(range);
    }
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toast.hidden = true;
    }, 12000);
  }

  const share = document.getElementById('share');
  if (share)
    share.addEventListener('click', async () => {
      const canonical = document.querySelector('link[rel="canonical"]');
      const url = canonical ? canonical.href : location.href;
      if (navigator.share) {
        try {
          await navigator.share({ title: document.title, url });
          return;
        } catch (error) {
          if (error && error.name === 'AbortError') return; // Dismissed.
        }
      }
      try {
        await navigator.clipboard.writeText(url);
      } catch {
        showLink(url);
        return;
      }
      const label = share.querySelector('span');
      label.textContent = 'Link copied';
      share.classList.add('copied');
      share.setAttribute('aria-label', 'Link copied');
      setTimeout(() => {
        label.textContent = 'Share';
        share.classList.remove('copied');
        share.setAttribute('aria-label', 'Share');
      }, 2000);
    });
})();
