// Is src/lib/rustcore/pkg really what GitHub CI built? Used by .github/workflows/wasm-package-check.yml.
//
// The package is copied in by hand from the artifact of a rust-core-wasm run. Its unit test
// (src/lib/rustcore/wasmPackage.test.js) knows only the Rust source hashes, so a wrong .wasm
// beside right hashes passes it. This compares the bytes with the artifact itself. It does not
// build again: a second build of the same source puts functions in another order.
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const PKG = 'src/lib/rustcore/pkg';
const WORKFLOW = '.github/workflows/rust-core-wasm.yml';
const ARTIFACT = 'bookledger-core-wasm-pkg';
const LOCK = 'desktop-rs/Cargo.lock';
// The Rust files that decide a figure. A new one is added here and in SOURCE.json.
export const RULE_FILES = [
  'desktop-rs/core/src/bill.rs',
  'desktop-rs/core/src/wide.rs',
  'desktop-rs/core/src/returns.rs',
  'desktop-rs/core/src/estimate.rs',
  'desktop-rs/core/src/loan.rs',
  'desktop-rs/core/src/purchase.rs',
  'desktop-rs/core/src/money.rs',
  'desktop-rs/core-wasm/src/lib.rs',
  'desktop-rs/core/src/statement.rs',
  'desktop-rs/core/src/ageing.rs',
  'desktop-rs/core/src/gst_return.rs',
  'desktop-rs/core/src/day_book.rs',
  'desktop-rs/core/src/payroll.rs',
];
const BY_HAND = ['README.md', 'SOURCE.json'];   // the two that are not generated
const NOT_COPIED = ['.gitignore'];              // wasm-pack writes one that ignores everything

/** The code that decides a figure: no comments, no tests, no blank lines. */
export function ruleOnly(rust) {
  return rust
    .replace(/\n#\[cfg\(test\)\]\s*\nmod tests[\s\S]*$/, '\n')
    .split('\n').map((l) => l.trim()).filter((l) => l && !l.startsWith('//')).join('\n');
}
export const ruleHash = (rust) => createHash('sha256').update(ruleOnly(rust)).digest('hex');

/** Which run and which commit the package says it comes from. Both go into commands: digits and hex only. */
export function readBuildInfo(text, repo) {
  const value = (key) => text.match(new RegExp(`^${key}=(.*)$`, 'm'))?.[1].trim() || '';
  const url = value('workflow_run');
  const start = `https://github.com/${repo}/actions/runs/`;
  const runId = url.startsWith(start) ? url.slice(start.length) : '';
  const commit = value('source_commit');
  if (!/^\d+$/.test(runId)) throw new Error(`BUILD_INFO.txt: workflow_run is not a run of ${repo}: "${url}"`);
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error(`BUILD_INFO.txt: source_commit is not a full commit: "${commit}"`);
  return { runId, commit };
}

/**
 * here, built   { file name: Buffer } of the package folder and of the artifact
 * run           the run as GitHub answers it; repo: this repository, owner/name
 * source        SOURCE.json
 * at, now       path => text, at the source commit and in this checkout
 */
export function checkPackage({ here, built, run, repo, commit, source, at, now }) {
  const errors = []; const warnings = [];
  if (run.path !== WORKFLOW) errors.push(`The run is of ${run.path}, not of ${WORKFLOW}.`);
  if (!['push', 'workflow_dispatch'].includes(run.event)) errors.push(`The run was started by ${run.event}, not by a push or by hand.`);
  if (!repo || run.head_repository?.full_name !== repo) errors.push(`The run built a branch of ${run.head_repository?.full_name}, not of ${repo}.`);
  if (run.conclusion !== 'success') errors.push(`The run did not succeed: ${run.conclusion || run.status}.`);
  if (run.head_sha !== commit) errors.push(`The run built ${run.head_sha}, BUILD_INFO.txt says ${commit}.`);
  if (source.commit !== commit) errors.push(`SOURCE.json says commit ${source.commit}, BUILD_INFO.txt says ${commit}.`);

  const mine = Object.keys(here).filter((f) => !BY_HAND.includes(f));
  const theirs = Object.keys(built).filter((f) => !NOT_COPIED.includes(f));
  if (!theirs.some((f) => f.endsWith('.wasm'))) errors.push('The artifact has no .wasm file.');
  for (const f of theirs.filter((x) => !mine.includes(x))) errors.push(`${f} is in the artifact and not in ${PKG}.`);
  for (const f of mine.filter((x) => !theirs.includes(x))) errors.push(`${f} is in ${PKG} and not in the artifact.`);
  for (const f of mine.filter((x) => theirs.includes(x))) {
    if (!here[f].equals(built[f])) errors.push(`${f} is not the file that CI built.`);
  }

  const rules = source.rule || {};
  for (const path of Object.keys(rules).filter((p) => !RULE_FILES.includes(p))) errors.push(`SOURCE.json lists ${path}, which is not one of the ${RULE_FILES.length} Rust files.`);
  for (const path of RULE_FILES) {
    const hash = rules[path];
    if (!hash) { errors.push(`SOURCE.json does not list ${path}.`); continue; }
    if (ruleHash(at(path)) !== hash) errors.push(`${path}: SOURCE.json does not hold the hash it had at the source commit.`);
    if (ruleHash(now(path)) !== hash) errors.push(`${path} has changed since the package was built: build it again (${PKG}/README.md, Rebuild).`);
  }
  if (at(LOCK) !== now(LOCK)) {
    warnings.push(`${LOCK} has changed since the package was built. The till shares that file, so the package may still be right; its next build will use the new versions.`);
  }
  return { errors, warnings };
}

const folder = (dir) => Object.fromEntries(readdirSync(dir).map((f) => [f, readFileSync(join(dir, f))]));

function main() {
  const root = fileURLToPath(new URL('../', import.meta.url));
  const repo = process.env.GITHUB_REPOSITORY;
  const run = (cmd, args) => execFileSync(cmd, args, { cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  const here = folder(join(root, PKG));
  const { runId, commit } = readBuildInfo(here['BUILD_INFO.txt'].toString(), repo);
  console.log(`Package of run ${runId}, commit ${commit}`);

  const dir = mkdtempSync(join(tmpdir(), 'wasm-package-'));
  try {
    run('gh', ['run', 'download', runId, '-R', repo, '-n', ARTIFACT, '-D', dir]);
  } catch (e) {
    throw new Error(`The artifact ${ARTIFACT} of run ${runId} could not be read. GitHub keeps it 90 days: if it is gone, build the package again (${PKG}/README.md, Rebuild).`, { cause: e });
  }
  run('git', ['fetch', '--quiet', '--depth=1', 'origin', commit]);

  const { errors, warnings } = checkPackage({
    here, built: folder(dir), repo, commit,
    run: JSON.parse(run('gh', ['api', `repos/${repo}/actions/runs/${runId}`])),
    source: JSON.parse(here['SOURCE.json'].toString()),
    at: (path) => run('git', ['show', `${commit}:${path}`]),
    now: (path) => readFileSync(join(root, path), 'utf8'),
  });
  for (const w of warnings) console.log(`::warning::${w}`);
  for (const e of errors) console.log(`::error::${e}`);
  if (errors.length) process.exit(1);
  console.log('The package is the one that CI built.');
}

// Started as a program, also through a linked folder; not when a test imports it.
if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) main();
