import { describe, expect, it } from 'vitest';
import { loadConfig, videoProfiles } from '../src/config.js';

const base = {
  CONTROL_PLANE_URL: 'http://localhost:18787',
  HOME_TOKEN: 'test-only-home-token',
};

describe('worker configuration', () => {
  it('reads what the team object sets and defaults the rest', () => {
    expect(loadConfig(base)).toEqual({
      CONTROL_PLANE_URL: 'http://localhost:18787',
      HOME_TOKEN: 'test-only-home-token',
      VIDEO_PROFILE: '1080p30',
      SCORE_DELAY_MS: 3000,
      FFMPEG_PATH: 'ffmpeg',
      LOG_LEVEL: 'info',
    });
  });

  it('reads the container values', () => {
    expect(
      loadConfig({
        ...base,
        CONTROL_PLANE_URL: 'http://api.internal/',
        VIDEO_PROFILE: '720p30',
        SCORE_DELAY_MS: '1500',
        FFMPEG_PATH: '/opt/media/ffmpeg',
        LOG_LEVEL: 'debug',
      }),
    ).toEqual({
      CONTROL_PLANE_URL: 'http://api.internal/',
      HOME_TOKEN: 'test-only-home-token',
      VIDEO_PROFILE: '720p30',
      SCORE_DELAY_MS: 1500,
      FFMPEG_PATH: '/opt/media/ffmpeg',
      LOG_LEVEL: 'debug',
    });
  });

  it('keeps nothing else from the environment', () => {
    const config = loadConfig({ ...base, WORKER_ID: 'match', SCORE_DIR: '/tmp/scorebug' });
    expect(Object.keys(config).sort()).toEqual([
      'CONTROL_PLANE_URL',
      'FFMPEG_PATH',
      'HOME_TOKEN',
      'LOG_LEVEL',
      'SCORE_DELAY_MS',
      'VIDEO_PROFILE',
    ]);
  });

  it('rejects bad values', () => {
    expect(() => loadConfig({ ...base, HOME_TOKEN: 'short' })).toThrow();
    expect(() => loadConfig({ ...base, CONTROL_PLANE_URL: 'not a url' })).toThrow();
    expect(() => loadConfig({ ...base, FFMPEG_PATH: '' })).toThrow();
    expect(() => loadConfig({ ...base, SCORE_DELAY_MS: '-1' })).toThrow();
    expect(() => loadConfig({ ...base, VIDEO_PROFILE: '4k' })).toThrow();
    // 4K can't run in real time on the standard-4 container, and the camera sends 1080p at most.
    expect(() => loadConfig({ ...base, VIDEO_PROFILE: '2160p30' })).toThrow();
    expect(Object.keys(videoProfiles)).not.toContain('2160p30');
  });

  it('sizes each profile', () => {
    expect(videoProfiles['720p30']).toEqual({
      width: 1280,
      height: 720,
      fps: 30,
      bitrateKbps: 3000,
    });
    expect(videoProfiles['1080p30']).toEqual({
      width: 1920,
      height: 1080,
      fps: 30,
      bitrateKbps: 6000,
    });
  });
});
