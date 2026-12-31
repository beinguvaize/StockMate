import { Buffer } from 'node:buffer';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import source from './pkg/SOURCE.json';
import { RULE_FILES, checkPackage, readBuildInfo, ruleHash } from '../../../scripts/check-wasm-package.mjs';

/** What wasm-package-check.yml says of a package (scripts/check-wasm-package.mjs), without GitHub. */
const SHA = 'a'.repeat(40);
const REPO = 'owner/repo';
const info = (over = {}) => Object.entries({ source_commit: SHA, workflow_run: `https://github.com/${REPO}/actions/runs/123`, ...over }).map(([k, v]) => `${k}=${v}`).join('\n');
const RUST = 'fn total() -> i64 { 1 }\n';
const good = () => {
  const made = { 'core.wasm': Buffer.from([0, 97, 115, 109, 1]), 'core.js': Buffer.from('export {}'), 'BUILD_INFO.txt': Buffer.from(info()) };
  const files = { ...Object.fromEntries(RULE_FILES.map((p) => [p, RUST])), 'desktop-rs/Cargo.lock': 'v1' };
  return {
    here: { ...made, 'README.md': Buffer.from('by hand'), 'SOURCE.json': Buffer.from('{}') },
    built: { ...made, '.gitignore': Buffer.from('*') },
    run: { path: '.github/workflows/rust-core-wasm.yml', event: 'workflow_dispatch', head_repository: { full_name: REPO }, conclusion: 'success', head_sha: SHA }, repo: REPO, commit: SHA,
    source: { commit: SHA, rule: Object.fromEntries(RULE_FILES.map((p) => [p, ruleHash(RUST)])) },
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

  it('takes a run started by a push or by hand', () => {
    const { run } = good();
    expect(said({ run: { ...run, event: 'push' } }).errors).toEqual([]);
    for (const event of ['pull_request', 'pull_request_target', 'schedule', undefined]) expect(said({ run: { ...run, event } }).errors).toEqual([expect.stringMatching(/^The run was started by/)]);
  });

  it('takes a run of a branch of this repository', () => {
    const { run } = good();
    for (const head_repository of [{ full_name: 'other/repo' }, null, undefined]) expect(said({ run: { ...run, head_repository } }).errors).toEqual([expect.stringMatching(/^The run built a branch of/)]);
    expect(said({ run: { ...run, head_repository: undefined }, repo: undefined }).errors).toHaveLength(1);
  });

  it('checks also when it is started through a linked folder', () => {
    const dir = mkdtempSync(join(tmpdir(), 'package-check-'));
    try {
      const link = join(dir, 'repo');
      symlinkSync(fileURLToPath(new URL('../../../', import.meta.url)), link);
      // No run of this repository name: it stops there, before any call to GitHub.
      const r = spawnSync(process.execPath, [join(link, 'scripts/check-wasm-package.mjs')], { encoding: 'utf8', env: { ...process.env, GITHUB_REPOSITORY: 'no/such' } });
      expect(r.status).not.toBe(0);
      expect(r.stderr).toContain('is not a run of no/such');
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  it('fails when a Rust file is another one, then or now; not on a comment or a test', () => {
    const { at } = good();
    const other = (text) => (p) => (p.endsWith('/bill.rs') ? text : at(p));
    expect(said({ at: other('fn total() -> i64 { 2 }') }).errors).toEqual([expect.stringMatching(/does not hold the hash it had at the source commit/)]);
    expect(said({ now: other('fn total() -> i64 { 2 }') }).errors).toEqual([expect.stringMatching(/has changed since the package was built/)]);
    expect(said({ now: other(`// a word\n${RUST}\n#[cfg(test)]\nmod tests { }`) }).errors).toEqual([]);
  });

  it('fails when SOURCE.json does not list exactly the Rust files of the rule', () => {
    expect(RULE_FILES.length).toBeGreaterThan(1);
    expect(Object.keys(source.rule).sort()).toEqual([...RULE_FILES].sort());
    const { rule } = good().source; const { 'desktop-rs/core/src/money.rs': _gone, ...less } = rule;
    const list = (r) => said({ source: { commit: SHA, rule: r } }).errors;
    expect(list(less)).toEqual(['SOURCE.json does not list desktop-rs/core/src/money.rs.']);
    expect(list({ 'desktop-rs/core/src/bill.rs': ruleHash(RUST) })).toHaveLength(RULE_FILES.length - 1);
    expect(list({})).toHaveLength(RULE_FILES.length);
    expect(list(undefined)).toHaveLength(RULE_FILES.length);
    expect(list({ ...rule, 'desktop-rs/core/src/other.rs': ruleHash(RUST) })).toEqual([expect.stringMatching(/lists desktop-rs\/core\/src\/other\.rs, which is not one of/)]);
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
