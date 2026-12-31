//! A pretend network receipt printer on 127.0.0.1 (raw port, like 9100), for tests and
//! the self-test. Each connection is one job; the bytes are kept for checking.

use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Behaviour {
    /// Takes every byte.
    Normal,
    /// Takes 256 bytes at a time with a pause between.
    Slow { delay_ms: u64 },
    /// Takes this many bytes, then hangs up (a printer switched off mid-job).
    DropAfter { bytes: usize },
    /// Accepts, never reads (a jammed printer).
    Stall,
}

pub struct FakePrinter {
    port: u16,
    jobs: Arc<Mutex<Vec<Vec<u8>>>>,
    stop: Arc<AtomicBool>,
}

impl FakePrinter {
    pub fn start(b: Behaviour) -> FakePrinter {
        Self::start_on(0, b).expect("bind 127.0.0.1")
    }

    /// Listens on `port` (0 = any free port).
    pub fn start_on(port: u16, b: Behaviour) -> std::io::Result<FakePrinter> {
        let l = TcpListener::bind(("127.0.0.1", port))?;
        let port = l.local_addr()?.port();
        l.set_nonblocking(true)?;
        let jobs = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (j, s) = (jobs.clone(), stop.clone());
        std::thread::spawn(move || {
            while !s.load(Ordering::Relaxed) {
                match l.accept() {
                    Ok((c, _)) => {
                        let j = j.clone();
                        std::thread::spawn(move || serve(c, b, j));
                    }
                    Err(_) => std::thread::sleep(Duration::from_millis(5)),
                }
            }
        });
        Ok(FakePrinter { port, jobs, stop })
    }

    /// A port nothing listens on (connecting is refused).
    pub fn closed_port() -> u16 {
        let l = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        l.local_addr().expect("addr").port()
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// Jobs received so far.
    pub fn jobs(&self) -> Vec<Vec<u8>> {
        self.jobs.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Waits (up to 10 s) until at least `n` jobs have finished arriving.
    pub fn wait_jobs(&self, n: usize) -> Vec<Vec<u8>> {
        let t = Instant::now();
        while self.jobs().len() < n && t.elapsed() < Duration::from_secs(10) {
            std::thread::sleep(Duration::from_millis(10));
        }
        self.jobs()
    }
}

impl Drop for FakePrinter {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

fn serve(mut c: TcpStream, b: Behaviour, jobs: Arc<Mutex<Vec<Vec<u8>>>>) {
    let _ = c.set_nonblocking(false);
    let _ = c.set_read_timeout(Some(Duration::from_secs(20)));
    let mut got = Vec::new();
    let mut buf = vec![0u8; 64 * 1024];
    match b {
        Behaviour::Stall => {
            std::thread::sleep(Duration::from_secs(15));
            return;
        }
        Behaviour::DropAfter { bytes } => {
            while got.len() < bytes {
                let want = (bytes - got.len()).min(buf.len());
                match c.read(&mut buf[..want]) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => got.extend_from_slice(&buf[..n]),
                }
            }
            // hang up with bytes still unread: the sender gets a reset
            return;
        }
        Behaviour::Normal | Behaviour::Slow { .. } => loop {
            let cap = if let Behaviour::Slow { .. } = b { 256 } else { buf.len() };
            match c.read(&mut buf[..cap]) {
                Ok(0) => break,
                Ok(n) => {
                    got.extend_from_slice(&buf[..n]);
                    if let Behaviour::Slow { delay_ms } = b {
                        std::thread::sleep(Duration::from_millis(delay_ms));
                    }
                }
                Err(_) => return,
            }
        },
    }
    jobs.lock().unwrap_or_else(|e| e.into_inner()).push(got);
}
