import { describe, it, expect } from 'vitest';
import { safeFromPath } from './safeRedirect';

describe('safeFromPath: back to the page asked for, never off-site', () => {
  it('same-app paths, with query and hash', () => {
    expect(safeFromPath({ pathname: '/settings', search: '?tab=pricing', hash: '' })).toBe('/settings?tab=pricing');
    expect(safeFromPath('/purchases?new=1')).toBe('/purchases?new=1');
    expect(safeFromPath({ pathname: '/sales', hash: '#top' })).toBe('/sales#top');
  });
  it('refuses anything that leaves the app', () => {
    for (const bad of ['https://evil.example', '//evil.example', '/\\evil.example', '\\\\evil', 'javascript:alert(1)',
      ' /settings', '/set tings', '/x\\y', '', null, undefined, 42, {}, { pathname: 'settings' }, { pathname: '//evil' }]) {
      expect(safeFromPath(bad)).toBeNull();
    }
  });
  it('never loops back to the sign-in pages', () => {
    expect(safeFromPath('/login')).toBeNull();
    expect(safeFromPath('/LOGIN')).toBeNull();
    expect(safeFromPath('/Reset-Password?x')).toBeNull();
    expect(safeFromPath('/login?x=1')).toBeNull();
    expect(safeFromPath('/register')).toBeNull();
    expect(safeFromPath('/reset-password')).toBeNull();
    expect(safeFromPath('/loginhelp')).toBe('/loginhelp');
  });
});
