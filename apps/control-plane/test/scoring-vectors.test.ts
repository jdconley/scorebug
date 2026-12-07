import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import type { MatchRules, ScoringOperation, ScoringState } from '@scorebug/protocol';
import {
  applyScoringOperation,
  initialScoringState,
  pendingSetEnd,
  ScoringError,
} from '../src/scoring.js';

/**
 * Replays the shared scoring vectors in packages/protocol/test-vectors/scoring.
 * The Swift scorer replays the same files, so both engines must agree after every step.
 *
 * `WRITE_SCORING_VECTORS=1` is authoring mode: it rewrites each step's `expect` and
 * `error` from scoring.ts (steps carry only `op`/`repeat`, plus an intended `error`
 * that must match what the engine does). Hand-check the result before committing.
 */

type Expectation = {
  score: ScoringState['score'];
  completedSets: ScoringState['completedSets'];
  status: ScoringState['status'];
  endReason: string | null;
  historyDepth: number;
  canUndo: boolean;
  pendingSetEnd: { winner: 'home' | 'away' } | null;
};
type Step = { op: ScoringOperation; repeat?: number; error?: string; expect?: Expectation };
type Vector = { name: string; rules: MatchRules; steps: Step[] };

const directory = new URL('../../../packages/protocol/test-vectors/scoring/', import.meta.url);
const authoring = process.env.WRITE_SCORING_VECTORS !== undefined;
if (authoring && process.env.CI)
  throw new Error('WRITE_SCORING_VECTORS must not be set in CI: it rewrites the vectors.');

function snapshot(state: ScoringState, rules: MatchRules): Expectation {
  return {
    score: state.score,
    completedSets: state.completedSets,
    status: state.status,
    endReason: state.endReason,
    historyDepth: state.history.length,
    canUndo: state.status === 'active' && state.history.length > 0,
    pendingSetEnd: pendingSetEnd(state, rules),
  };
}

function errorCode(
  state: ScoringState,
  rules: MatchRules,
  operation: ScoringOperation,
): string | null {
  try {
    applyScoringOperation(state, rules, operation);
    return null;
  } catch (error) {
    if (error instanceof ScoringError) return error.code;
    throw error;
  }
}

function author(vector: Vector): Vector {
  let state = initialScoringState();
  const steps = vector.steps.map((step, index): Step => {
    const where = `${vector.name} step ${index}`;
    const code = errorCode(state, vector.rules, step.op);
    const result: Step = { op: step.op };
    if (step.repeat !== undefined && step.repeat !== 1) result.repeat = step.repeat;
    if (step.error !== undefined || code !== null) {
      if (code !== step.error)
        throw new Error(`${where}: intended error ${step.error ?? 'none'}, engine gave ${code}`);
      result.error = code as string;
      return result;
    }
    for (let i = 0; i < (step.repeat ?? 1); i++)
      state = applyScoringOperation(state, vector.rules, step.op);
    result.expect = JSON.parse(JSON.stringify(snapshot(state, vector.rules))) as Expectation;
    return result;
  });
  return { name: vector.name, rules: vector.rules, steps };
}

function stringify(file: { vectors: Vector[] }): string {
  // Escape every non-ASCII character so exotic whitespace (U+FEFF, U+00A0) survives editors.
  return (
    JSON.stringify(file, null, 2).replace(
      /[\u0080-￿]/g,
      (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`,
    ) + '\n'
  );
}

const files = readdirSync(directory)
  .filter((name) => name.endsWith('.json'))
  .sort();
const loaded = files.map((name) => {
  const path = new URL(name, directory);
  let file = JSON.parse(readFileSync(path, 'utf8')) as { vectors: Vector[] };
  if (authoring) {
    file = { vectors: file.vectors.map(author) };
    writeFileSync(path, stringify(file));
  }
  return { name, vectors: file.vectors };
});

describe('shared scoring vectors', () => {
  it('has a complete vector set', () => {
    const expected = [
      'caps.json',
      'deciding-set.json',
      'end-match.json',
      'overrides.json',
      'points.json',
      'rules.json',
      'undo.json',
    ];
    for (const name of expected) {
      const file = loaded.find((candidate) => candidate.name === name);
      expect(file, `${name} exists`).toBeDefined();
      expect(file?.vectors.length, `${name} has vectors`).toBeGreaterThan(0);
    }
    const all = loaded.flatMap((file) => file.vectors);
    expect(all.length).toBeGreaterThanOrEqual(40);
    expect(new Set(all.map((vector) => vector.name)).size).toBe(all.length);
    for (const vector of all) {
      expect(vector.steps.length, vector.name).toBeGreaterThan(0);
      for (const step of vector.steps) {
        if (step.error === undefined) expect(step.expect, vector.name).toBeDefined();
        else expect(step.repeat ?? 1, vector.name).toBe(1);
      }
    }
  });

  for (const file of loaded) {
    describe(file.name, () => {
      for (const vector of file.vectors) {
        it(vector.name, () => {
          let state = initialScoringState();
          vector.steps.forEach((step, index) => {
            const where = `step ${index}`;
            if (step.error !== undefined) {
              const before = structuredClone(state);
              expect(errorCode(state, vector.rules, step.op), where).toBe(step.error);
              expect(state, where).toEqual(before);
              return;
            }
            for (let i = 0; i < (step.repeat ?? 1); i++)
              state = applyScoringOperation(state, vector.rules, step.op);
            expect(snapshot(state, vector.rules), where).toEqual(step.expect);
          });
        });
      }
    });
  }
});
