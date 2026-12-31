/**
 * Loading a file of the Rust core must never reload the page.
 *
 * main.jsx reloads when a lazy file is missing (vite:preloadError): after a
 * deploy that is how a page finds its new files. The core is only a second
 * opinion, so a missing file of ITS OWN must not do that: it would reload in
 * the middle of a bill, and again after every reload. quietImport names the
 * file while it loads; isQuietLoadError tells main.jsx to leave that one be.
 */
const loading = new Map(); // file name -> how many loads of it are running

/** `load()` (an `import('./<name>.js')`), with its failure kept away from the page's reload. */
export function quietImport(name, load) {
  loading.set(name, (loading.get(name) || 0) + 1);
  const done = () => { if (loading.get(name) > 1) loading.set(name, loading.get(name) - 1); else loading.delete(name); };
  let p;
  try { p = Promise.resolve(load()); } catch (e) { p = Promise.reject(e); }
  return p.then((m) => { done(); return m; }, (e) => { done(); throw e; });
}

/**
 * Is this vite:preloadError one of ours? The browser's message names the file
 * (Chrome, Firefox). Safari's names none: then it is ours if one of ours is
 * loading. A page's own missing file still reloads.
 */
export function isQuietLoadError(event) {
  if (!loading.size) return false;
  const file = /([\w.-]+)\.(?:m?js|css|jsx)\b(?!.*\.(?:m?js|css|jsx)\b)/.exec(String(event?.payload?.message || ''))?.[1];
  if (!file) return true;
  return [...loading.keys()].some((n) => file === n || file.startsWith(`${n}-`));
}
