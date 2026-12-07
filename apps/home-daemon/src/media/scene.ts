import type { NextCard, ScorebugOverlay, TeamScene } from '@scorebug/protocol';

export type FramePlan = {
  background: 'camera' | 'dead';
  audio: 'camera' | 'silence';
  overlay: { kind: 'scorebug'; overlay: ScorebugOverlay } | { kind: 'card'; card: NextCard };
};

/** What one output frame is made of, given the team's scene and whether the camera is live. */
export function planFrame(scene: TeamScene, cameraConnected: boolean): FramePlan {
  if (scene.kind === 'match')
    return {
      background: cameraConnected ? 'camera' : 'dead',
      audio: cameraConnected ? 'camera' : 'silence',
      overlay: { kind: 'scorebug', overlay: scene.overlay },
    };
  return {
    background: scene.showCamera && cameraConnected ? 'camera' : 'dead',
    audio: 'silence',
    overlay: { kind: 'card', card: scene.card },
  };
}
