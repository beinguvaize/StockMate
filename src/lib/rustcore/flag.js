/**
 * The Rust core shadow's switch, on its own so a page can ask "is it on?"
 * without loading the shadow (shadow.js) or the core. Off for everyone; on only
 * when BOTH the signed-in shop is the demo shop AND this browser has
 * localStorage['bl.rustShadow'] === '1'.
 */
export const DEMO_TENANT_ID = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
export const FLAG_KEY = 'bl.rustShadow';

export function browserStorage() {
  try {
    return typeof localStorage !== 'undefined' ? localStorage : null;
  } catch {
    return null; // storage blocked (private mode, sandboxed frame)
  }
}

/** True only for the demo shop with the browser flag set. Never throws. */
export function shadowEnabled(tenantId, storage = browserStorage()) {
  try {
    if (tenantId !== DEMO_TENANT_ID || !storage) return false;
    return storage.getItem(FLAG_KEY) === '1';
  } catch {
    return false;
  }
}

/**
 * Stage 3a's switch, separate from the shadow's: the Rust core DRIVES the POS
 * screen's sums (drive.js). Same rule: the demo shop AND this browser's
 * localStorage['bl.rustDrive'] === '1'. Off for every real shop.
 */
export const DRIVE_FLAG_KEY = 'bl.rustDrive';

/** True only for the demo shop with the drive flag set. Never throws. */
export function driveEnabled(tenantId, storage = browserStorage()) {
  try {
    if (tenantId !== DEMO_TENANT_ID || !storage) return false;
    return storage.getItem(DRIVE_FLAG_KEY) === '1';
  } catch {
    return false;
  }
}
