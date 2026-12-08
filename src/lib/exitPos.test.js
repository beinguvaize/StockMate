import { describe, it, expect } from 'vitest';
import { exitPosTarget } from './exitPos';

describe('Exit POS target', () => {
  it('goes back when the router has an earlier entry', () => {
    expect(exitPosTarget({ idx: 3 })).toBe(-1);
    expect(exitPosTarget({ idx: 1, usr: null, key: 'x' })).toBe(-1);
  });
  it('goes home when Sales was the first screen', () => {
    expect(exitPosTarget({ idx: 0 })).toBe('/');
    expect(exitPosTarget(null)).toBe('/');
    expect(exitPosTarget(undefined)).toBe('/');
    expect(exitPosTarget({ idx: '2' })).toBe('/');
  });
});
