import { loadConfig, videoProfiles } from './config.js';
import { createLogger } from './logger.js';
import { TeamClient } from './team-client.js';
import { ffmpegMedia, TeamWorker } from './team-worker.js';

const config = loadConfig();
const log = createLogger(config.LOG_LEVEL);
const worker = new TeamWorker({
  client: new TeamClient(config.CONTROL_PLANE_URL, config.HOME_TOKEN),
  profile: videoProfiles[config.VIDEO_PROFILE],
  scoreDelayMs: config.SCORE_DELAY_MS,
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
  scoreDelayMs: config.SCORE_DELAY_MS,
});
worker.start();
