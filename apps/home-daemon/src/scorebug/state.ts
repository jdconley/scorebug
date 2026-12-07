import { z } from 'zod';
import { SCOREBUG_STYLES, type ScorebugOverlay } from '@scorebug/protocol';

const integer = z.number().int().min(0).max(999);
const side = z.enum(['home', 'away']);
const team = z.object({
  name: z.string().min(1).max(256),
  shortName: z.string().min(1).max(64),
  color: z.string().max(32),
});
export const scorebugOverlaySchema = z.object({
  style: z.enum(SCOREBUG_STYLES),
  label: z.string().max(256).nullable(),
  bestOf: z.union([z.literal(3), z.literal(5)]),
  teams: z.object({ home: team, away: team }),
  score: z.object({
    home: integer,
    away: integer,
    set: integer.min(1),
    homeSets: integer,
    awaySets: integer,
  }),
  completedSets: z
    .array(z.object({ set: integer.min(1), home: integer, away: integer, winner: side }))
    .max(5),
  serving: side.nullable(),
});

/** Canonical file contents; the pipeline re-renders only when this text changes. */
export function serializeScorebugOverlay(overlay: ScorebugOverlay): string {
  return `${JSON.stringify(overlay)}\n`;
}

/** Null for anything that is not a complete overlay. */
export function parseScorebugOverlay(text: string): ScorebugOverlay | null {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return null;
  }
  const parsed = scorebugOverlaySchema.safeParse(value);
  return parsed.success ? parsed.data : null;
}
