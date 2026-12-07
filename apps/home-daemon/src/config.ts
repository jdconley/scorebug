import { z } from 'zod';

/** What the team object sets when it starts the container (team-stream.ts `containerEnv`). */
const schema = z.object({
  CONTROL_PLANE_URL: z.string().url(),
  HOME_TOKEN: z.string().min(16),
  VIDEO_PROFILE: z
    .enum(['240p30', '360p30', '540p30', '720p30', '1080p30', '2160p30'])
    .default('1080p30'),
  /** Hold every scene change this long so it lines up with the delayed camera. */
  SCORE_DELAY_MS: z.coerce.number().int().min(0).max(5000).default(3000),
  FFMPEG_PATH: z.string().min(1).default('ffmpeg'),
  LOG_LEVEL: z.enum(['debug', 'info', 'warn', 'error']).default('info'),
});

export type Config = z.infer<typeof schema>;

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  return schema.parse(env);
}

export const videoProfiles = {
  '240p30': { width: 426, height: 240, fps: 30, bitrateKbps: 350 },
  '360p30': { width: 640, height: 360, fps: 30, bitrateKbps: 600 },
  '540p30': { width: 960, height: 540, fps: 30, bitrateKbps: 1500 },
  '720p30': { width: 1280, height: 720, fps: 30, bitrateKbps: 3000 },
  '1080p30': { width: 1920, height: 1080, fps: 30, bitrateKbps: 6000 },
  '2160p30': { width: 3840, height: 2160, fps: 30, bitrateKbps: 18000 },
} as const;

export type VideoProfile = (typeof videoProfiles)[keyof typeof videoProfiles];
