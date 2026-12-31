import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * The "new version is ready" notice: shown only while this page runs an old
 * build, closed until the next screen change, never in the desktop app, and
 * the three plain-word states of the Reload button.
 */
let state = { stale: false, dismissed: false };
let electron = false;
vi.mock('../lib/swUpdateInstance', () => ({
  swUpdater: {
    subscribe: () => () => {},
    getState: () => state,
    requestReload: vi.fn(),
    dismiss: vi.fn(),
  },
}));
vi.mock('../lib/offline/mode', () => ({ isElectron: () => electron }));
globalThis.React = React;
const { default: UpdateNotice, UpdateNoticeView, UPDATE_WORDS } = await import('./UpdateNotice.jsx');

const text = (el) => renderToStaticMarkup(el).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();

describe('update notice', () => {
  beforeEach(() => { state = { stale: false, dismissed: false }; electron = false; });

  it('up to date: nothing', () => {
    expect(renderToStaticMarkup(<UpdateNotice />)).toBe('');
  });

  it('old build: one line and Reload', () => {
    state = { stale: true, dismissed: false };
    const t = text(<UpdateNotice />);
    expect(t).toContain('A new version is ready.');
    expect(t).toContain('Reload');
    expect(renderToStaticMarkup(<UpdateNotice />)).toContain('aria-label="Close"');
  });

  it('closed: hidden until the next screen change', () => {
    state = { stale: true, dismissed: true };
    expect(renderToStaticMarkup(<UpdateNotice />)).toBe('');
  });

  it('desktop app: never, even if stale', () => {
    state = { stale: true, dismissed: false };
    electron = true;
    expect(renderToStaticMarkup(<UpdateNotice />)).toBe('');
  });

  it('unsaved work: asks first, in plain words, with a way out', () => {
    const t = text(<UpdateNoticeView mode="unsaved" />);
    expect(t).toContain('You have unsaved work on this screen. Reload anyway?');
    expect(t).toContain('Reload anyway');
    expect(t).toContain('Keep working');
  });

  it('saving: says so and does not offer to force it', () => {
    const t = text(<UpdateNoticeView mode="saving" />);
    expect(t).toContain(UPDATE_WORDS.saving);
    expect(t).not.toContain('Reload anyway');
  });

  it('sits in the page flow, not floating over buttons', () => {
    const html = renderToStaticMarkup(<UpdateNoticeView mode="ready" />);
    expect(html).not.toMatch(/\bfixed\b|\babsolute\b|\bsticky\b/);
  });
});
