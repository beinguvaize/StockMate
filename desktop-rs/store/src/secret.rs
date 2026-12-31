//! Secret bytes: wiped when dropped, never printed. Moved from the till's `keycopy.rs`
//! (the spare key copy) because opening the database (`secure.rs`) needs them too.

/// Bytes that are wiped when dropped and never printed.
pub struct SecretBytes(Vec<u8>);

impl SecretBytes {
    pub fn new(v: Vec<u8>) -> SecretBytes {
        SecretBytes(v)
    }
    pub fn bytes(&self) -> &[u8] {
        &self.0
    }
    /// Hands the bytes over (to the HTTP request); the caller owns wiping from here.
    pub fn take(mut self) -> Vec<u8> {
        std::mem::take(&mut self.0)
    }
}

impl Drop for SecretBytes {
    fn drop(&mut self) {
        wipe(&mut self.0);
    }
}

impl std::fmt::Debug for SecretBytes {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "<{} secret bytes>", self.0.len())
    }
}

/// Overwrites with zeros in a way the compiler may not drop.
pub fn wipe(b: &mut [u8]) {
    for x in b.iter_mut() {
        // SAFETY: a valid, aligned &mut u8.
        unsafe { std::ptr::write_volatile(x, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

/// Wipes a String's bytes in place, then empties it.
pub fn wipe_string(s: &mut String) {
    // SAFETY: zero bytes are valid UTF-8.
    unsafe { wipe(s.as_bytes_mut()) };
    s.clear();
}
