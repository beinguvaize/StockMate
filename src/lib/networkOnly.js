/**
 * Marks a read that must come from the server or fail: the service worker does
 * not answer it with a saved copy (pwaCaching.js, supabaseReads, has this same
 * value). X-Client-Info because every request already carries it, so the
 * server's cross-site rules allow it.
 */
export const NETWORK_ONLY = 'bookledger-network-only';

/** @param query a supabase-js query that has not been sent */
export const networkOnly = (query) => query.setHeader('X-Client-Info', NETWORK_ONLY);
