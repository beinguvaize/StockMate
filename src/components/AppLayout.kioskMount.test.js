import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

// The Sales page asks the desktop window for full screen when it mounts and
// leaves full screen when it unmounts. If the layout renders the page from two
// different places (one for full screen, one for the normal shell), entering
// full screen remounts the page, which leaves full screen, which remounts it
// again: the window flips for ever and the POS never loads. So the page must be
// rendered from exactly one place.
const src = readFileSync(join(dirname(fileURLToPath(import.meta.url)), 'AppLayout.jsx'), 'utf8');

describe('AppLayout keeps the page mounted across POS full screen', () => {
  it('renders <MainContent> from one place only', () => {
    const uses = src.match(/<MainContent\b/g) || [];
    expect(uses.length).toBe(1);
  });

  it('does not put the page inside a full-screen-or-not branch', () => {
    expect(src).not.toMatch(/kioskMode\s*\?\s*\(\s*<div[^>]*>\s*<MainContent/);
  });
});
