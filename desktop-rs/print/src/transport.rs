//! Getting the bytes to the printer. One trait, three ways:
//! - Windows spooler, RAW (OpenPrinter / StartDocPrinter "RAW" / WritePrinter): any
//!   printer installed in Windows, USB included, bytes passed through untouched;
//! - TCP to the printer's raw port (9100);
//! - a folder: each job written as a file (trying the till without a printer).

use crate::printer::Target;
use std::io::Write;
use std::time::Duration;

/// Why a job did not reach the printer. `detail` is the system's own words.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fault {
    pub kind: FaultKind,
    pub detail: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FaultKind {
    /// No printer is set.
    NotSet,
    /// Could not reach it: off, unplugged, wrong address, refused the connection.
    Unreachable,
    /// It stopped answering part-way, or never answered in time.
    Timeout,
    /// The connection dropped during the job (some or none of it printed).
    Lost,
    /// Windows has no printer by that name.
    NotFound,
    /// Anything else the system reported.
    Other,
}

impl FaultKind {
    /// Code for the screens (`Words.print-fault`).
    pub fn code(self) -> i32 {
        match self {
            FaultKind::NotSet => 1,
            FaultKind::Unreachable => 2,
            FaultKind::Timeout => 3,
            FaultKind::Lost => 4,
            FaultKind::NotFound => 5,
            FaultKind::Other => 6,
        }
    }
}

impl std::fmt::Display for Fault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}: {}", self.kind, self.detail)
    }
}

pub trait Transport: Send {
    /// Sends one whole job. Ok only when every byte was handed over.
    fn send(&mut self, job_name: &str, bytes: &[u8]) -> Result<(), Fault>;
}

pub fn open(target: &Target) -> Box<dyn Transport> {
    match target {
        Target::None => Box::new(NotSet),
        Target::Tcp { host, port } => Box::new(Tcp { host: host.clone(), port: *port, connect: Duration::from_secs(3), write: Duration::from_secs(10) }),
        Target::Folder(dir) => Box::new(Folder { dir: dir.into() }),
        Target::Windows(name) => Box::new(Spooler { name: name.clone() }),
    }
}

struct NotSet;
impl Transport for NotSet {
    fn send(&mut self, _: &str, _: &[u8]) -> Result<(), Fault> {
        Err(Fault { kind: FaultKind::NotSet, detail: String::new() })
    }
}

// ---------------------------------------------------------------------------- TCP 9100

pub struct Tcp {
    pub host: String,
    pub port: u16,
    pub connect: Duration,
    pub write: Duration,
}

fn io_fault(e: &std::io::Error, connecting: bool) -> Fault {
    use std::io::ErrorKind as K;
    let kind = match e.kind() {
        K::TimedOut | K::WouldBlock => FaultKind::Timeout,
        _ if connecting => FaultKind::Unreachable,
        K::BrokenPipe | K::ConnectionReset | K::ConnectionAborted | K::UnexpectedEof | K::NotConnected => FaultKind::Lost,
        _ => FaultKind::Other,
    };
    Fault { kind, detail: e.to_string() }
}

impl Transport for Tcp {
    fn send(&mut self, _: &str, bytes: &[u8]) -> Result<(), Fault> {
        use std::net::ToSocketAddrs;
        let addrs: Vec<_> = (self.host.as_str(), self.port)
            .to_socket_addrs()
            .map_err(|e| Fault { kind: FaultKind::Unreachable, detail: format!("{}:{}: {e}", self.host, self.port) })?
            .collect();
        let mut last = None;
        let mut stream = None;
        for a in &addrs {
            match std::net::TcpStream::connect_timeout(a, self.connect) {
                Ok(s) => {
                    stream = Some(s);
                    break;
                }
                Err(e) => last = Some(e),
            }
        }
        let Some(mut s) = stream else {
            // Not connected = not reachable, whether refused or timed out (Windows retries
            // a refused connect for ~2 s, so a closed port can look like a timeout there).
            let detail = last.map(|e| e.to_string()).unwrap_or_else(|| "no address".into());
            return Err(Fault { kind: FaultKind::Unreachable, detail: format!("{}:{}: {detail}", self.host, self.port) });
        };
        let _ = s.set_write_timeout(Some(self.write));
        let _ = s.set_nodelay(true);
        for chunk in bytes.chunks(4096) {
            s.write_all(chunk).map_err(|e| io_fault(&e, false))?;
        }
        s.flush().map_err(|e| io_fault(&e, false))?;
        // Close our side, then wait (briefly) for the printer to close or say nothing:
        // a reset here means the printer dropped the job.
        let _ = s.shutdown(std::net::Shutdown::Write);
        let _ = s.set_read_timeout(Some(Duration::from_millis(300)));
        let mut sink = [0u8; 64];
        match std::io::Read::read(&mut s, &mut sink) {
            Err(e) if matches!(e.kind(), std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted) => Err(io_fault(&e, false)),
            _ => Ok(()),
        }
    }
}

// ---------------------------------------------------------------------------- folder

pub struct Folder {
    pub dir: std::path::PathBuf,
}

impl Transport for Folder {
    fn send(&mut self, job_name: &str, bytes: &[u8]) -> Result<(), Fault> {
        let f = |e: std::io::Error| Fault { kind: FaultKind::Other, detail: format!("{}: {e}", self.dir.display()) };
        std::fs::create_dir_all(&self.dir).map_err(f)?;
        let safe: String = job_name.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' }).collect();
        let tmp = self.dir.join(format!("{safe}.part"));
        let dst = self.dir.join(format!("{safe}.bin"));
        std::fs::write(&tmp, bytes).map_err(f)?;
        std::fs::rename(&tmp, &dst).map_err(f)
    }
}

// ---------------------------------------------------------------------------- spooler

pub struct Spooler {
    pub name: String,
}

#[cfg(not(windows))]
impl Transport for Spooler {
    fn send(&mut self, _: &str, _: &[u8]) -> Result<(), Fault> {
        Err(Fault { kind: FaultKind::NotFound, detail: format!("{}: Windows printers are only on Windows", self.name) })
    }
}

/// Printers installed in Windows (local and network connections), by name.
#[cfg(not(windows))]
pub fn installed_printers() -> Result<Vec<String>, Fault> {
    Ok(Vec::new())
}

#[cfg(windows)]
pub(crate) mod win {
    use super::{Fault, FaultKind};
    use windows_sys::Win32::Foundation::GetLastError;
    use windows_sys::Win32::Graphics::Printing::*;

    pub fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    pub fn last(step: &str, name: &str) -> Fault {
        let code = unsafe { GetLastError() };
        let e = std::io::Error::from_raw_os_error(code as i32);
        // 1801 ERROR_INVALID_PRINTER_NAME
        let kind = if code == 1801 { FaultKind::NotFound } else { FaultKind::Other };
        Fault { kind, detail: format!("{name}: {step}: {e}") }
    }

    pub fn send(name: &str, job: &str, bytes: &[u8]) -> Result<(), Fault> {
        let wname = wide(name);
        let wjob = wide(job);
        let wraw = wide("RAW");
        unsafe {
            let mut h: PRINTER_HANDLE = std::mem::zeroed();
            if OpenPrinterW(wname.as_ptr(), &mut h, std::ptr::null()) == 0 {
                return Err(last("OpenPrinter", name));
            }
            let doc = DOC_INFO_1W { pDocName: wjob.as_ptr() as *mut u16, pOutputFile: std::ptr::null_mut(), pDatatype: wraw.as_ptr() as *mut u16 };
            let r = (|| {
                if StartDocPrinterW(h, 1, &doc as *const DOC_INFO_1W) == 0 {
                    return Err(last("StartDocPrinter", name));
                }
                let r = (|| {
                    if StartPagePrinter(h) == 0 {
                        return Err(last("StartPagePrinter", name));
                    }
                    let mut off = 0usize;
                    while off < bytes.len() {
                        let n = (bytes.len() - off).min(64 * 1024) as u32;
                        let mut written = 0u32;
                        if WritePrinter(h, bytes[off..].as_ptr() as *const core::ffi::c_void, n, &mut written) == 0 {
                            return Err(last("WritePrinter", name));
                        }
                        if written == 0 {
                            return Err(Fault { kind: FaultKind::Lost, detail: format!("{name}: WritePrinter took 0 bytes") });
                        }
                        off += written as usize;
                    }
                    if EndPagePrinter(h) == 0 {
                        return Err(last("EndPagePrinter", name));
                    }
                    Ok(())
                })();
                let end = EndDocPrinter(h);
                r?;
                if end == 0 {
                    return Err(last("EndDocPrinter", name));
                }
                Ok(())
            })();
            ClosePrinter(h);
            r
        }
    }

    pub fn installed() -> Result<Vec<String>, Fault> {
        unsafe {
            let flags = PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS;
            let mut needed = 0u32;
            let mut count = 0u32;
            EnumPrintersW(flags, std::ptr::null(), 4, std::ptr::null_mut(), 0, &mut needed, &mut count);
            if needed == 0 {
                return Ok(Vec::new());
            }
            // u64 storage keeps the PRINTER_INFO_4W array aligned
            let mut buf = vec![0u64; (needed as usize).div_ceil(8)];
            if EnumPrintersW(flags, std::ptr::null(), 4, buf.as_mut_ptr() as *mut u8, needed, &mut needed, &mut count) == 0 {
                return Err(last("EnumPrinters", "Windows"));
            }
            let infos = std::slice::from_raw_parts(buf.as_ptr() as *const PRINTER_INFO_4W, count as usize);
            let mut out = Vec::new();
            for i in infos {
                if i.pPrinterName.is_null() {
                    continue;
                }
                let mut n = 0;
                while *i.pPrinterName.add(n) != 0 {
                    n += 1;
                }
                out.push(String::from_utf16_lossy(std::slice::from_raw_parts(i.pPrinterName, n)));
            }
            Ok(out)
        }
    }
}

#[cfg(windows)]
impl Transport for Spooler {
    fn send(&mut self, job_name: &str, bytes: &[u8]) -> Result<(), Fault> {
        win::send(&self.name, job_name, bytes)
    }
}

#[cfg(windows)]
pub fn installed_printers() -> Result<Vec<String>, Fault> {
    win::installed()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fakeprinter::{FakePrinter, Behaviour};

    fn tcp(port: u16) -> Tcp {
        Tcp { host: "127.0.0.1".into(), port, connect: Duration::from_millis(500), write: Duration::from_millis(800) }
    }

    #[test]
    fn tcp_delivers_every_byte() {
        let fake = FakePrinter::start(Behaviour::Normal);
        let job: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        tcp(fake.port()).send("bill", &job).expect("sent");
        assert_eq!(fake.wait_jobs(1), vec![job]);
    }

    #[test]
    fn tcp_slow_printer_still_gets_it() {
        let fake = FakePrinter::start(Behaviour::Slow { delay_ms: 150 });
        let job = vec![0x1Bu8; 3000];
        tcp(fake.port()).send("bill", &job).expect("slow is fine within the write timeout");
        assert_eq!(fake.wait_jobs(1), vec![job]);
    }

    #[test]
    fn tcp_refused_is_unreachable() {
        let port = FakePrinter::closed_port();
        let e = tcp(port).send("bill", b"x").unwrap_err();
        assert_eq!(e.kind, FaultKind::Unreachable, "{e}");
        assert!(!e.detail.is_empty());
    }

    #[test]
    fn tcp_disconnect_mid_job_is_an_error() {
        let fake = FakePrinter::start(Behaviour::DropAfter { bytes: 10_000 });
        let job = vec![0u8; 2_000_000];
        let e = tcp(fake.port()).send("bill", &job).unwrap_err();
        assert!(matches!(e.kind, FaultKind::Lost | FaultKind::Other | FaultKind::Timeout), "{e}");
    }

    #[test]
    fn tcp_silent_printer_times_out() {
        let fake = FakePrinter::start(Behaviour::Stall);
        let job = vec![0u8; 8_000_000];
        let e = tcp(fake.port()).send("bill", &job).unwrap_err();
        assert!(matches!(e.kind, FaultKind::Timeout | FaultKind::Lost), "{e}");
    }

    #[test]
    fn folder_writes_whole_files() {
        let dir = std::env::temp_dir().join(format!("till-print-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut f = Folder { dir: dir.clone() };
        f.send("C1/26-27/5", b"abc").unwrap();
        assert_eq!(std::fs::read(dir.join("C1_26-27_5.bin")).unwrap(), b"abc");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
