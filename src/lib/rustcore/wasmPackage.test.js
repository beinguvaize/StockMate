import { createHash } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { gzipSync } from 'node:zlib';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, it, expect } from 'vitest';
import source from './pkg/SOURCE.json';

/**
 * The checked-in WebAssembly package (./pkg) is built in GitHub CI and copied
 * in by hand, so three things can go wrong without anybody noticing: the Rust
 * bill rule moves on and the web keeps the old one, the file grows, or
 * somebody imports it straight and every shop downloads it.
 */
const root = fileURLToPath(new URL('../../../', import.meta.url));
const text = (p) => readFileSync(join(root, p), 'utf8');

/** The code that decides a figure: no comments, no tests, no blank lines. */
function ruleOnly(rust) {
  return rust
    .replace(/\n#\[cfg\(test\)\]\s*\nmod tests[\s\S]*$/, '\n')
    .split('\n').map((l) => l.trim()).filter((l) => l && !l.startsWith('//')).join('\n');
}

describe('the checked-in Rust core package', () => {
  it('was built from the bill rule that is in desktop-rs now', () => {
    const now = Object.fromEntries(Object.keys(source.rule).map((p) => [p, createHash('sha256').update(ruleOnly(text(p))).digest('hex')]));
    expect(now, 'The Rust bill rule changed: rebuild ./pkg (pkg/README.md, Rebuild), then put these hashes in pkg/SOURCE.json').toEqual(source.rule);
    expect(text('src/lib/rustcore/pkg/BUILD_INFO.txt')).toContain(`source_commit=${source.commit}`);
  });

  // A budget for the planned rules, not a line just above today's size: gzip gives
  // about 1,000 bytes more on the build server's Node than on a Mac. Going over it
  // means splitting the file, not raising the number.
  it('stays small: at most 310,000 bytes, 120,000 gzipped', () => {
    const wasm = readFileSync(join(root, 'src/lib/rustcore/pkg/bookledger_core_wasm_bg.wasm'));
    expect(wasm.length).toBeLessThanOrEqual(310_000);
    expect(gzipSync(wasm, { level: 9 }).length).toBeLessThanOrEqual(120_000);
  });

  it('is loaded in one place, on demand: never part of a page', () => {
    const users = readdirSync(join(root, 'src'), { recursive: true })
      .filter((f) => /\.jsx?$/.test(f) && !/\.test\.jsx?$/.test(f) && !f.includes('rustcore/pkg/'))
      .filter((f) => /['"][^'"]*bookledger_core_wasm[^'"]*['"]/.test(text(join('src', f))));
    expect(users).toEqual(['lib/rustcore/shadow.js']);
    const imports = text('src/lib/rustcore/shadow.js').split('\n').filter((l) => /['"][^'"]*bookledger_core_wasm/.test(l));
    expect(imports).toHaveLength(1);
    expect(imports[0]).toMatch(/import\('\.\/pkg\/bookledger_core_wasm\.js'\)/);
  });
});
