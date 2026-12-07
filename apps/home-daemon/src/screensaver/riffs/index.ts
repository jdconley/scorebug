import type { RiffDefinition } from '../riff.js';
import { bounce } from './bounce.js';
import { fireworks } from './fireworks.js';
import { flyers } from './flyers.js';
import { pipes } from './pipes.js';
import { ribbons } from './ribbons.js';
import { starfield } from './starfield.js';

/** Every riff in the rotation. */
export const RIFFS: readonly RiffDefinition[] = [
  bounce,
  starfield,
  ribbons,
  pipes,
  fireworks,
  flyers,
];
