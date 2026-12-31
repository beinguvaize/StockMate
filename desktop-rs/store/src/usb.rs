//! The USB drive that the owner chose for backups, found again by a mark on the drive itself:
//! an empty file `drive-<32 hex digits>.id` in the drive's `bookledger-backup` folder. So the
//! drive letter, the USB port and the drive's name do not matter, and several tills can use
//! one drive: they all go by the same mark. The id is in the file's NAME because a name is
//! there whole or not at all, also when the drive is pulled out.
//!
//! Formatting the drive removes the mark: it must then be chosen again. That is on purpose,
//! the copies are gone too.

use crate::backup::{io, BackupFail};
use crate::folder::identity;
use std::path::{Path, PathBuf};

/// Where the copies go, at the top of the drive.
pub const FOLDER: &str = "bookledger-backup";

pub(crate) fn is_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn mark(folder: &Path, id: &str) -> PathBuf {
    folder.join(format!("drive-{id}.id"))
}

/// A real folder or file, not a link to one.
fn real(p: &Path, folder: bool) -> bool {
    p.symlink_metadata().is_ok_and(|m| if folder { m.is_dir() } else { m.is_file() })
}

/// The backup folder of the drive with this mark, among the drives `roots`.
pub fn find(id: &str, roots: &[PathBuf]) -> Result<PathBuf, BackupFail> {
    if !is_id(id) {
        return Err(BackupFail::NoDrive);
    }
    let mut found: Vec<PathBuf> = roots.iter().map(|r| r.join(FOLDER)).filter(|f| real(f, true) && real(&mark(f, id), false)).collect();
    // one drive under two letters is one drive
    let mut seen = Vec::new();
    found.retain(|f| match identity(f) {
        Ok(i) if seen.contains(&i) => false,
        Ok(i) => {
            seen.push(i);
            true
        }
        Err(_) => false,
    });
    match found.len() {
        0 => Err(BackupFail::NoDrive),
        1 => Ok(found.remove(0)),
        _ => Err(BackupFail::TwoDrives),
    }
}

/// Makes the drive at `root` a backup drive and returns its id. A drive that is one already
/// keeps its mark (another till may use it), unless a second drive in `roots` has the same.
pub fn choose(root: &Path, roots: &[PathBuf]) -> Result<String, BackupFail> {
    if !root.is_dir() {
        return Err(BackupFail::NoDrive);
    }
    if inside_the_pc(root) {
        return Err(BackupFail::Target(format!("{}: this disk is inside the PC, so it is lost with the PC", root.display())));
    }
    let folder = root.join(FOLDER);
    match std::fs::create_dir(&folder) {
        Err(e) if !real(&folder, true) => return Err(io(&folder, e)),
        _ => {}
    }
    let mut ids: Vec<String> = std::fs::read_dir(&folder)
        .map_err(|e| io(&folder, e))?
        .filter_map(|e| Some(e.ok()?.file_name().to_str()?.strip_prefix("drive-")?.strip_suffix(".id")?.to_owned()))
        .filter(|id| is_id(id) && real(&mark(&folder, id), false))
        .collect();
    ids.sort();
    // with `root` itself, also if the caller left it out
    let all: Vec<PathBuf> = roots.iter().cloned().chain([root.to_path_buf()]).collect();
    if let Some(id) = ids.into_iter().find(|id| find(id, &all).is_ok()) {
        // a write-protected drive is told now, not tonight
        let probe = folder.join(format!("drive-{id}.try"));
        std::fs::write(&probe, "").map_err(|e| io(&probe, e))?;
        let _ = std::fs::remove_file(&probe);
        return Ok(id);
    }
    let mut b = [0u8; 16];
    getrandom::fill(&mut b).map_err(|e| BackupFail::Io(e.to_string()))?;
    let id: String = b.iter().map(|b| format!("{b:02x}")).collect();
    let file = mark(&folder, &id);
    std::fs::File::create_new(&file).and_then(|f| f.sync_all()).map_err(|e| io(&file, e))?;
    #[cfg(unix)]
    std::fs::File::open(&folder).and_then(|f| f.sync_all()).map_err(|e| io(&folder, e))?;
    Ok(id)
}

/// Is this drive (`E:\`) on a disk that is built into the PC? By the way the disk is connected,
/// because Windows calls big USB disks "fixed" too. Not known = no.
#[cfg(windows)]
pub fn inside_the_pc(root: &Path) -> bool {
    use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
    use windows_sys::Win32::System::IO::DeviceIoControl;
    const IOCTL_STORAGE_QUERY_PROPERTY: u32 = 0x002d_1400;
    // STORAGE_BUS_TYPE: SCSI, ATAPI, ATA, RAID, SAS, SATA, storage spaces, NVMe, UFS
    const BUILT_IN: [u32; 9] = [1, 2, 3, 8, 10, 11, 16, 17, 19];
    let Some(letter) = root.to_str().filter(|r| r.len() == 3 && r.ends_with(":\\")).map(|r| &r[..2]) else { return false };
    let Ok(disk) = std::fs::File::options().access_mode(0).open(format!("\\\\.\\{letter}")) else { return false };
    // STORAGE_PROPERTY_QUERY: the device, the standard question
    let ask = [0u32; 3];
    // STORAGE_DEVICE_DESCRIPTOR: BusType is the u32 at byte 28
    let mut answer = [0u32; 256];
    let mut got = 0u32;
    // SAFETY: an open handle, and buffers of the sizes given that outlive the call.
    let ok = unsafe { DeviceIoControl(disk.as_raw_handle() as _, IOCTL_STORAGE_QUERY_PROPERTY, ask.as_ptr().cast(), 12, answer.as_mut_ptr().cast(), 1024, &mut got, std::ptr::null_mut()) };
    ok != 0 && got >= 32 && BUILT_IN.contains(&answer[7])
}

#[cfg(unix)]
pub fn inside_the_pc(_: &Path) -> bool {
    false
}

/// The drives that are there now, without the one that holds the till's data in `dir`. No
/// network drives and no CDs. For a list to pick from, leave out those [`inside_the_pc`].
#[cfg(windows)]
pub fn drives(dir: &Path) -> Vec<PathBuf> {
    use windows_sys::Win32::Storage::FileSystem::{GetDriveTypeW, GetLogicalDrives};
    use windows_sys::Win32::System::Diagnostics::Debug::{SetThreadErrorMode, SEM_FAILCRITICALERRORS};
    const REMOVABLE: u32 = 2;
    const FIXED: u32 = 3;
    // SAFETY: plain calls; the string ends in a zero and outlives the call.
    let letters = unsafe {
        // an empty card reader must not put up a "no disk in the drive" box
        SetThreadErrorMode(SEM_FAILCRITICALERRORS, std::ptr::null_mut());
        GetLogicalDrives()
    };
    let roots = (0..26u8).filter(|n| letters >> n & 1 == 1).map(|n| format!("{}:\\", (b'A' + n) as char)).filter(|r| {
        let wide: Vec<u16> = r.encode_utf16().chain([0]).collect();
        // SAFETY: as above.
        matches!(unsafe { GetDriveTypeW(wide.as_ptr()) }, REMOVABLE | FIXED)
    });
    others(dir, roots.map(PathBuf::from))
}

/// macOS, where the till is only developed.
#[cfg(unix)]
pub fn drives(dir: &Path) -> Vec<PathBuf> {
    let all = std::fs::read_dir("/Volumes").into_iter().flatten().filter_map(|e| Some(e.ok()?.path())).filter(|p| real(p, true));
    let system = identity(Path::new("/")).ok().map(|i| i.0);
    others(dir, all).into_iter().filter(|p| identity(p).ok().map(|i| i.0) != system).collect()
}

/// What the screen says about a drive: its name ("SHOP BACKUP", "" = none or not readable) and
/// the free bytes on it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Drive {
    pub root: PathBuf,
    pub name: String,
    pub free: Option<u64>,
}

#[cfg(windows)]
pub fn about(root: &Path) -> Drive {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{GetDiskFreeSpaceExW, GetVolumeInformationW};
    let wide: Vec<u16> = root.as_os_str().encode_wide().chain([0]).collect();
    let (mut label, mut free) = ([0u16; 261], 0u64);
    let none = std::ptr::null_mut;
    // SAFETY: `wide` ends in a zero, the buffers have the sizes given, all outlive the calls;
    // what is not asked for is null, which both calls allow.
    let (named, sized) = unsafe {
        (
            GetVolumeInformationW(wide.as_ptr(), label.as_mut_ptr(), label.len() as u32, none(), none(), none(), std::ptr::null_mut(), 0),
            GetDiskFreeSpaceExW(wide.as_ptr(), &mut free, std::ptr::null_mut(), std::ptr::null_mut()),
        )
    };
    let end = label.iter().position(|c| *c == 0).unwrap_or(0);
    let name = if named != 0 { String::from_utf16_lossy(&label[..end]) } else { String::new() };
    Drive { root: root.to_path_buf(), name, free: (sized != 0).then_some(free) }
}

#[cfg(unix)]
pub fn about(root: &Path) -> Drive {
    use std::os::unix::ffi::OsStrExt;
    let free = std::ffi::CString::new(root.as_os_str().as_bytes()).ok().and_then(|p| {
        // SAFETY: plain numbers, for which zeros are a value; the string and the struct
        // outlive the call.
        let mut v: libc::statvfs = unsafe { std::mem::zeroed() };
        let ok = unsafe { libc::statvfs(p.as_ptr(), &mut v) } == 0;
        ok.then(|| v.f_bavail as u64 * v.f_frsize as u64)
    });
    let name = root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    Drive { root: root.to_path_buf(), name, free }
}

fn others(dir: &Path, roots: impl Iterator<Item = PathBuf>) -> Vec<PathBuf> {
    let own = identity(dir).ok().map(|i| i.0);
    roots.filter(|r| identity(r).is_ok_and(|i| Some(i.0) != own)).collect()
}
