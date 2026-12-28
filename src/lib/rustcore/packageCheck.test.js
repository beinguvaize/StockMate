import { Buffer } from 'node:buffer';
import { describe, expect, it } from 'vitest';
import { checkPackage, readBuildInfo, ruleHash } from '../../../scripts/check-wasm-package.mjs';

/** What wasm-package-check.yml says of a package (scripts/check-wasm-package.mjs), without GitHub. */
const SHA = 'a'.repeat(40);
const REPO = 'owner/repo';
const info = (over = {}) => Object.entries({ source_commit: SHA, workflow_run: `https://github.com/${REPO}/actions/runs/123`, ...over }).map(([k, v]) => `${k}=${v}`).join('\n');
const RUST = 'fn total() -> i64 { 1 }\n';
const good = () => {
  const made = { 'core.wasm': Buffer.from([0, 97, 115, 109, 1]), 'core.js': Buffer.from('export {}'), 'BUILD_INFO.txt': Buffer.from(info()) };
  const files = { 'core/src/bill.rs': RUST, 'desktop-rs/Cargo.lock': 'v1' };
  return {
    here: { ...made, 'README.md': Buffer.from('by hand'), 'SOURCE.json': Buffer.from('{}') },
    built: { ...made, '.gitignore': Buffer.from('*') },
    run: { path: '.github/workflows/rust-core-wasm.yml', conclusion: 'success', head_sha: SHA }, commit: SHA,
    source: { commit: SHA, rule: { 'core/src/bill.rs': ruleHash(RUST) } },
    at: (p) => files[p], now: (p) => files[p],
  };
};
const said = (over) => checkPackage({ ...good(), ...over });

describe('the check of the Rust package against its CI artifact', () => {
  it('passes the package that CI built', () => expect(said()).toEqual({ errors: [], warnings: [] }));

  it('fails on one changed byte, a missing file and a file too many', () => {
    const { here, built } = good();
    expect(said({ here: { ...here, 'core.wasm': Buffer.from([0, 97, 115, 109, 2]) } }).errors).toEqual(['core.wasm is not the file that CI built.']);
    const { 'core.js': _gone, ...less } = here;
    expect(said({ here: less }).errors).toEqual([expect.stringMatching(/^core\.js is in the artifact and not in/)]);
    expect(said({ here: { ...here, 'more.js': Buffer.from('') } }).errors).toEqual([expect.stringMatching(/^more\.js is in .* and not in the artifact/)]);
    expect(said({ here: {}, built: { '.gitignore': built['.gitignore'] } }).errors).toEqual(['The artifact has no .wasm file.']);
  });

  it('fails on another workflow, a run that failed and another commit', () => {
    const { run, source } = good();
    expect(said({ run: { ...run, path: '.github/workflows/ci.yml' } }).errors).toHaveLength(1);
    expect(said({ run: { ...run, conclusion: 'failure' } }).errors).toHaveLength(1);
    expect(said({ run: { ...run, head_sha: 'b'.repeat(40) } }).errors).toHaveLength(1);
    expect(said({ source: { ...source, commit: 'b'.repeat(40) } }).errors).toHaveLength(1);
  });

  it('fails when a Rust file is another one, then or now; not on a comment or a test', () => {
    const { at } = good();
    const other = (text) => (p) => (p.endsWith('.rs') ? text : at(p));
    expect(said({ at: other('fn total() -> i64 { 2 }') }).errors).toEqual([expect.stringMatching(/does not hold the hash it had at the source commit/)]);
    expect(said({ now: other('fn total() -> i64 { 2 }') }).errors).toEqual([expect.stringMatching(/has changed since the package was built/)]);
    expect(said({ now: other(`// a word\n${RUST}\n#[cfg(test)]\nmod tests { }`) }).errors).toEqual([]);
    expect(said({ source: { commit: SHA, rule: {} } }).errors).toEqual(['SOURCE.json lists no Rust file.']);
  });

  it('only warns when Cargo.lock has changed: the till shares it', () => {
    const { at } = good();
    const r = said({ now: (p) => (p.endsWith('Cargo.lock') ? 'v2' : at(p)) });
    expect(r.errors).toEqual([]);
    expect(r.warnings).toEqual([expect.stringMatching(/Cargo\.lock has changed/)]);
  });

  it('takes only a run of this repository and a full commit', () => {
    expect(readBuildInfo(info(), REPO)).toEqual({ runId: '123', commit: SHA });
    for (const over of [{ workflow_run: 'https://github.com/other/repo/actions/runs/123' }, { workflow_run: `https://github.com/${REPO}/actions/runs/123/x` }, { workflow_run: '' }, { source_commit: 'main' }, { source_commit: '--all' }]) {
      expect(() => readBuildInfo(info(over), REPO), JSON.stringify(over)).toThrow(/BUILD_INFO/);
    }
  });
});
