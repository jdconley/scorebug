import { describe, expect, it } from 'vitest';
import { Delayed } from '../src/media/delay.js';

describe('Delayed', () => {
  it('holds a change for the delay and shows the first value at once', () => {
    let time = 1000;
    const delayed = new Delayed<string>(500, () => time);
    expect(delayed.current()).toBeUndefined();
    delayed.push('a', 'k1');
    expect(delayed.current()).toBe('a');
    time = 1100;
    delayed.push('b', 'k2');
    time = 1599;
    expect(delayed.current()).toBe('a');
    time = 1600;
    expect(delayed.current()).toBe('b');
  });
  it('ignores a repeated key', () => {
    let time = 0;
    const delayed = new Delayed<string>(100, () => time);
    delayed.push('a', 'k');
    time = 10;
    delayed.push('changed', 'k');
    time = 500;
    expect(delayed.current()).toBe('a');
  });
  it('steps through several pending values in order', () => {
    let time = 0;
    const delayed = new Delayed<number>(100, () => time);
    delayed.push(1, 'a');
    time = 10;
    delayed.push(2, 'b');
    time = 20;
    delayed.push(3, 'c');
    time = 115;
    expect(delayed.current()).toBe(2);
    time = 500;
    expect(delayed.current()).toBe(3);
  });
});
