import { loadConfig, videoProfiles } from './config.js';
import { createLogger } from './logger.js';
import { CAMERA_DELAY_MS } from './media/camera-buffer.js';
import { TeamClient } from './team-client.js';
import { ffmpegMedia, TeamWorker } from './team-worker.js';

const config = loadConfig();
const log = createLogger(config.LOG_LEVEL);
const scoreDelayMs = config.SCORE_DELAY_MS + CAMERA_DELAY_MS;
const worker = new TeamWorker({
  client: new TeamClient(config.CONTROL_PLANE_URL, config.HOME_TOKEN),
  profile: videoProfiles[config.VIDEO_PROFILE],
  scoreDelayMs,
  media: ffmpegMedia(config.FFMPEG_PATH, log),
  log,
});

let stopping = false;
const shutdown = async () => {
  if (stopping) return;
  stopping = true;
  await worker.close();
  process.exit(0);
};
process.on('SIGINT', () => void shutdown());
process.on('SIGTERM', () => void shutdown());

log.info('worker_started', {
  profile: config.VIDEO_PROFILE,
  scoreDelayMs,
});
worker.start();
