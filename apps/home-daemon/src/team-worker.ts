import type { TeamScene, WorkerStatusReport, WorkerTeamState } from '@scorebug/protocol';
import type { Logger } from './logger.js';
import { CameraSource, type MediaSize } from './media/camera-source.js';
import { Compositor, type CompositorCamera, type CompositorEncoder } from './media/compositor.js';
import { deadTimeBackground } from './media/dead-time.js';
import { Delayed } from './media/delay.js';
import { Encoder, type EncoderState } from './media/encoder.js';
import { cardLines, nextCardSvg } from './media/next-card.js';
import { overlayLayer, type OverlayLayer } from './media/overlay-layer.js';
import { planFrame, type FramePlan } from './media/scene.js';
import type { OverlaySize } from './scorebug/layout.js';
import { renderScorebugRgba, renderSvgRgba } from './scorebug/render.js';

const POLL_MS = 500;
const REPORT_MS = 2000;
/** How often the delayed scene is checked: one frame at 30 fps. */
const REFRESH_MS = 33;
/** Reports between `team_stream_stats` lines (one a minute). */
const STATS_EVERY = 30;

export type WorkerCamera = CompositorCamera & {
  readonly connected: boolean;
  readonly playoutStats: CameraSource['playoutStats'];
  start(): void;
  stop(): Promise<void>;
};
export type WorkerEncoder = CompositorEncoder & {
  readonly state: EncoderState;
  readonly frames: number;
  readonly dropped: number;
  start(): void;
  stop(): Promise<void>;
};
export type WorkerCompositor = {
  readonly written: number;
  readonly skipped: number;
  start(): void;
  stop(): void;
};

/** Makes the three media parts of a stream; FFmpeg in production, fakes in tests. */
export type MediaFactory = {
  camera(options: {
    url: () => string | null;
    size: MediaSize;
    active?: () => boolean;
  }): WorkerCamera;
  encoder(options: { publishUrl: string; size: MediaSize; bitrateKbps: number }): WorkerEncoder;
  compositor(options: {
    size: OverlaySize;
    fps: number;
    camera: CompositorCamera;
    encoder: CompositorEncoder;
    plan: () => FramePlan;
    layer: () => OverlayLayer;
  }): WorkerCompositor;
};

export function ffmpegMedia(ffmpegPath: string, log: Logger): MediaFactory {
  return {
    camera: (options) => new CameraSource({ ...options, ffmpegPath, log }),
    encoder: (options) => new Encoder({ ...options, ffmpegPath, log }),
    compositor: (options) =>
      new Compositor({
        ...options,
        background: deadTimeBackground({ ...options.size, fps: options.fps }),
        log,
      }),
  };
}

export type RenderLayer = (
  scene: TeamScene,
  size: OverlaySize,
  now: number,
) => Promise<OverlayLayer>;

/** The scene's overlay (the scorebug, or the Next card at `now`) as a blendable layer. */
export const renderLayer: RenderLayer = async (scene, size, now) => {
  if (scene.kind === 'match')
    return overlayLayer(await renderScorebugRgba(scene.overlay, size), size);
  return overlayLayer(await renderSvgRgba(nextCardSvg(scene.card, now, size), size), size);
};

/** Changes exactly when the scene's drawn layer does (the card's minute text included). */
function layerKey(scene: TeamScene, now: number): string {
  return scene.kind === 'match'
    ? `match:${JSON.stringify(scene.overlay)}`
    : `card:${JSON.stringify(cardLines(scene.card, now))}`;
}

const empty = new Uint8Array(0);
const noLayer: OverlayLayer = {
  bounds: null,
  y: empty,
  u: empty,
  v: empty,
  alpha: empty,
  chromaAlpha: empty,
};

type Shown = { scene: TeamScene; key: string; layer: OverlayLayer };

type Run = {
  streamId: string;
  publishUrl: string;
  cameraUrl: string | null;
  latestScene: TeamScene;
  scenes: Delayed<TeamScene>;
  camera: WorkerCamera;
  encoder: WorkerEncoder;
  compositor: WorkerCompositor;
  /** What the compositor draws: the delayed scene whose layer is ready. */
  shown: Shown;
  rendering: boolean;
  failedKey: string | null;
  refresh: ReturnType<typeof setInterval>;
  reports: number;
};

type Client = {
  state(): Promise<WorkerTeamState | null>;
  status(report: WorkerStatusReport): Promise<void>;
};

/**
 * One team stream in the container. Polls the team object every 500 ms; the first state
 * starts the camera source, the encoder and the compositor, which then run until the state
 * goes null or names another stream. Scene and camera changes never restart them: scenes go
 * through the score delay and the camera source follows the camera URL.
 */
export class TeamWorker {
  private readonly client: Client;
  private readonly size: MediaSize;
  private readonly bitrateKbps: number;
  private readonly scoreDelayMs: number;
  private readonly media: MediaFactory;
  private readonly render: RenderLayer;
  private readonly log: Logger | undefined;

  private run: Run | undefined;
  private closed = false;
  private pollTimer: ReturnType<typeof setTimeout> | undefined;
  private reportTimer: ReturnType<typeof setInterval> | undefined;
  private polling: Promise<void> | undefined;
  private unavailable = false;
  private reportingFailed = false;

  constructor(options: {
    client: Client;
    profile: MediaSize & { bitrateKbps: number };
    scoreDelayMs: number;
    media: MediaFactory;
    render?: RenderLayer;
    log?: Logger;
  }) {
    const { width, height, fps, bitrateKbps } = options.profile;
    this.client = options.client;
    this.size = { width, height, fps };
    this.bitrateKbps = bitrateKbps;
    this.scoreDelayMs = options.scoreDelayMs;
    this.media = options.media;
    this.render = options.render ?? renderLayer;
    this.log = options.log;
  }

  start(): void {
    this.polling = this.poll();
    this.reportTimer = setInterval(() => void this.report(), REPORT_MS);
  }

  /** Stops polling and reporting, then the running stream. */
  async close(): Promise<void> {
    this.closed = true;
    clearTimeout(this.pollTimer);
    clearInterval(this.reportTimer);
    await this.polling;
    await this.stopRun();
  }

  private async poll(): Promise<void> {
    let state: WorkerTeamState | null;
    try {
      state = await this.client.state();
      if (this.unavailable) this.log?.info('control_recovered');
      this.unavailable = false;
    } catch (error) {
      // Keep whatever is running: the team object ends the stream by stopping the container.
      if (!this.unavailable) this.log?.warn('control_unavailable', { error: errorText(error) });
      this.unavailable = true;
      this.schedulePoll();
      return;
    }
    try {
      await this.apply(state);
    } catch (error) {
      this.log?.error('worker_apply_failed', { error: errorText(error) });
    }
    this.schedulePoll();
  }

  private schedulePoll(): void {
    if (this.closed) return;
    this.pollTimer = setTimeout(() => {
      this.polling = this.poll();
    }, POLL_MS);
  }

  private async apply(state: WorkerTeamState | null): Promise<void> {
    if (this.closed) return;
    const run = this.run;
    // A new stream (or a recreated view input) needs a new encoder.
    if (run && (!state || state.streamId !== run.streamId || state.publishUrl !== run.publishUrl))
      await this.stopRun();
    if (!state) return;
    const current = this.run ?? this.startRun(state);
    current.cameraUrl = state.cameraUrl;
    current.latestScene = state.scene;
    current.scenes.push(state.scene, JSON.stringify(state.scene));
  }

  private startRun(state: WorkerTeamState): Run {
    const size = this.size;
    const camera = this.media.camera({
      url: () => run.cameraUrl,
      size,
      active: () =>
        run.latestScene.kind === 'match' ||
        run.latestScene.showCamera ||
        run.shown.scene.kind === 'match' ||
        run.shown.scene.showCamera,
    });
    const encoder = this.media.encoder({
      publishUrl: state.publishUrl,
      size,
      bitrateKbps: this.bitrateKbps,
    });
    const compositor = this.media.compositor({
      size: { width: size.width, height: size.height },
      fps: size.fps,
      camera,
      encoder,
      plan: () => planFrame(run.shown.scene, camera.connected),
      layer: () => run.shown.layer,
    });
    const run: Run = {
      streamId: state.streamId,
      publishUrl: state.publishUrl,
      cameraUrl: state.cameraUrl,
      latestScene: state.scene,
      scenes: new Delayed<TeamScene>(this.scoreDelayMs, () => Date.now()),
      camera,
      encoder,
      compositor,
      shown: { scene: state.scene, key: '', layer: noLayer },
      rendering: false,
      failedKey: null,
      refresh: setInterval(() => this.refresh(run), REFRESH_MS),
      reports: 0,
    };
    this.run = run;
    run.scenes.push(state.scene, JSON.stringify(state.scene));
    this.refresh(run);
    camera.start();
    encoder.start();
    compositor.start();
    this.log?.info('team_stream_started', { streamId: state.streamId, ...size });
    return run;
  }

  /** Shows the delayed scene, re-rendering its layer only when what it draws changed. */
  private refresh(run: Run): void {
    const scene = run.scenes.current();
    if (!scene || this.run !== run) return;
    const now = Date.now();
    const key = layerKey(scene, now);
    if (key === run.shown.key) {
      run.shown.scene = scene;
      return;
    }
    if (run.rendering || key === run.failedKey) return;
    run.rendering = true;
    void this.render(scene, { width: this.size.width, height: this.size.height }, now)
      .then((layer) => {
        if (this.run !== run) return;
        run.shown = { scene, key, layer };
        run.failedKey = null;
      })
      .catch((error: unknown) => {
        // Keep the last layer; this scene is not tried again until it changes.
        run.failedKey = key;
        this.log?.error('layer_render_failed', { error: errorText(error) });
      })
      .finally(() => {
        run.rendering = false;
      });
  }

  private async stopRun(): Promise<void> {
    const run = this.run;
    if (!run) return;
    this.run = undefined;
    clearInterval(run.refresh);
    run.compositor.stop();
    await Promise.all([run.camera.stop(), run.encoder.stop()]);
    this.log?.info('team_stream_stopped', { streamId: run.streamId, ...this.stats(run) });
  }

  private async report(): Promise<void> {
    const run = this.run;
    if (!run) return;
    if (++run.reports % STATS_EVERY === 0)
      this.log?.info('team_stream_stats', { streamId: run.streamId, ...this.stats(run) });
    try {
      await this.client.status({
        streamId: run.streamId,
        output: run.encoder.state,
        camera: run.camera.connected ? 'connected' : 'absent',
        frames: run.encoder.frames,
      });
      if (this.reportingFailed) this.log?.info('status_recovered');
      this.reportingFailed = false;
    } catch (error) {
      if (!this.reportingFailed) this.log?.warn('status_unavailable', { error: errorText(error) });
      this.reportingFailed = true;
    }
  }

  private stats(run: Run) {
    return {
      frames: run.encoder.frames,
      written: run.compositor.written,
      dropped: run.encoder.dropped,
      skipped: run.compositor.skipped,
      cameraPlayout: run.camera.playoutStats,
      camera: run.camera.connected ? 'connected' : 'absent',
    };
  }
}

/** Error messages only: never a stack, and the client's never carry URLs. */
function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
