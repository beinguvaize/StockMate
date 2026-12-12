//! How the bytes reach a real printer. EVERYTHING IN THIS FILE IS UNTESTED: no printer
//! was attached during the spike. It compiles on every target; the Windows spooler path
//! only on Windows.
#![allow(dead_code)]
use std::io::Write;
use std::time::Duration;

/// UNTESTED. Network printers (most Epson/TVS/Xprinter LAN models): raw TCP port 9100.
pub fn send_tcp(host: &str, bytes: &[u8]) -> std::io::Result<()> {
    let addr = format!("{host}:9100").parse().map_err(|e| std::io::Error::other(format!("{e}")))?;
    let mut s = std::net::TcpStream::connect_timeout(&addr, Duration::from_secs(3))?;
    s.set_write_timeout(Some(Duration::from_secs(10)))?;
    s.write_all(bytes)?;
    s.flush()
}

/// UNTESTED. Serial / USB-serial (COM3, /dev/tty.usbserial-*): the port is opened and
/// configured (baud, 8N1, RTS/CTS flow control) by the `serialport` crate, which escpos
/// wraps as escpos::driver::SerialPortDriver (feature "serial_port"). Sketch:
///   let d = escpos::driver::SerialPortDriver::open("COM3", 115_200, Some(Duration::from_secs(5)))?;
/// Raster receipts at 9600 baud take ~1 min (see b2_report.txt): require 115200 + flow control.
pub const SERIAL_NOTE: &str = "see SerialPortDriver";

/// UNTESTED. USB printer class on Windows WITHOUT the spooler: escpos feature "usbprint"
/// (Windows-only, opens the \\?\USB#VID_... device path). With libusb (feature "usb"/
/// "native_usb") Windows needs the WinUSB driver bound via Zadig, which replaces the
/// vendor driver - not acceptable on a shop PC. Prefer the spooler below.
pub const USB_NOTE: &str = "see UsbPrintDriver / NativeUsbDriver";

/// UNTESTED. Windows spooler, RAW datatype: the path every installed receipt printer
/// (USB, LAN or Bluetooth) supports, and the one that coexists with the vendor driver.
/// winspool: OpenPrinterW -> StartDocPrinterW(DOC_INFO_1 { pDatatype: "RAW" }) ->
/// StartPagePrinter -> WritePrinter(bytes) -> EndPagePrinter -> EndDocPrinter -> ClosePrinter.
/// The `printers` crate (2.x) wraps this: printers::get_printer_by_name(name)?.print(bytes, ..)
/// - its job options must select RAW, otherwise the driver renders the bytes as text.
#[cfg(windows)]
pub fn send_spooler_raw(_printer: &str, _bytes: &[u8]) -> Result<(), String> {
    Err("UNTESTED: implement with windows-sys winspool calls listed above".into())
}
