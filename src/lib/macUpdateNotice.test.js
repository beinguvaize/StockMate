import { describe, it, expect } from 'vitest';
import { macNoticeTitle } from './macUpdateNotice';

describe('Mac update notice', () => {
  it('says which version is out', () => {
    expect(macNoticeTitle('1.6.39')).toBe('Version 1.6.39 is available');
    expect(macNoticeTitle(undefined)).toBe('A new version is available');
  });
});
