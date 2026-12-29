//! Native physical memory inventory probes (SMBIOS / macOS system_profiler /
//! Windows GetSystemFirmwareTable).
//!
//! Invoked at most once per [`crate::NativeState`] lifetime because physical
//! DIMM topology is static hardware. Failures or missing permissions return
//! `None` quietly.

use sbm_parser::types::MemoryHardware;

/// Maximum SMBIOS table bytes read from sysfs or firmware (256 KiB).
#[cfg(any(target_os = "linux", target_os = "windows"))]
const MAX_SMBIOS_BYTES: usize = 256 * 1024;

/// Maximum time a hardware probe subprocess (`dmidecode`, `system_profiler`)
/// may run before being terminated so it can never stall native collection.
#[cfg(any(target_os = "linux", target_os = "macos"))]
const PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// Maximum stdout bytes retained from a hardware probe subprocess (512 KiB).
#[cfg(any(target_os = "linux", target_os = "macos"))]
const MAX_PROBE_OUTPUT_BYTES: u64 = 512 * 1024;

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn run_probe_command(program: &str, args: &[&str]) -> Option<String> {
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0);

    let mut child = cmd.spawn().ok()?;
    let stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout.take(MAX_PROBE_OUTPUT_BYTES).read_to_end(&mut buf);
        buf
    });

    let deadline = Instant::now() + PROBE_TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if Instant::now() >= deadline => {
                // SAFETY: sending SIGKILL to `-pid` targets the child's own
                // process group created by `process_group(0)`.
                unsafe {
                    libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL);
                }
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };

    let bytes = reader.join().ok()?;
    let status = status?;
    if !status.success() {
        return None;
    }
    String::from_utf8(bytes).ok()
}

#[cfg(target_os = "linux")]
pub(crate) fn probe() -> Option<MemoryHardware> {
    use std::io::Read;

    if let Ok(file) = std::fs::File::open("/sys/firmware/dmi/tables/DMI") {
        let mut bytes = Vec::new();
        if file
            .take(MAX_SMBIOS_BYTES as u64)
            .read_to_end(&mut bytes)
            .is_ok()
        {
            if let Some(hw) = sbm_parser::mem_hw::parse_smbios_memory(&bytes) {
                return Some(hw);
            }
        }
    }

    // Fallback for non-root Linux agents where `/sys/firmware/dmi/tables/DMI`
    // is 0400 root-only, trying `dmidecode` or passwordless `sudo -n dmidecode`.
    let try_dmidecode = |program: &str, args: &[&str]| -> Option<MemoryHardware> {
        let text = run_probe_command(program, args)?;
        sbm_parser::mem_hw::parse_dmidecode_memory(&text)
    };
    try_dmidecode("dmidecode", &["-t", "16,17"])
        .or_else(|| try_dmidecode("/usr/sbin/dmidecode", &["-t", "16,17"]))
        .or_else(|| try_dmidecode("sudo", &["-n", "dmidecode", "-t", "16,17"]))
}

#[cfg(target_os = "macos")]
pub(crate) fn probe() -> Option<MemoryHardware> {
    let text = run_probe_command("/usr/sbin/system_profiler", &["SPMemoryDataType", "-json"])?;
    sbm_parser::mem_hw::parse_macos_memory_hw(&text)
}

#[cfg(target_os = "windows")]
pub(crate) fn probe() -> Option<MemoryHardware> {
    const RSMB: u32 = u32::from_be_bytes(*b"RSMB");
    const RAW_SMBIOS_HEADER_LEN: usize = 8;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetSystemFirmwareTable(
            firmware_table_provider_signature: u32,
            firmware_table_id: u32,
            p_firmware_table_buffer: *mut u8,
            buffer_size: u32,
        ) -> u32;
    }

    // SAFETY: Querying required buffer size with a null pointer and 0 length is
    // the documented Win32 usage of GetSystemFirmwareTable.
    let size = unsafe { GetSystemFirmwareTable(RSMB, 0, std::ptr::null_mut(), 0) } as usize;
    if size <= RAW_SMBIOS_HEADER_LEN || size > MAX_SMBIOS_BYTES + RAW_SMBIOS_HEADER_LEN {
        return None;
    }
    let mut buf = vec![0u8; size];
    // SAFETY: `buf` is allocated with `size` bytes matching the length passed.
    let written =
        unsafe { GetSystemFirmwareTable(RSMB, 0, buf.as_mut_ptr(), size as u32) } as usize;
    if written <= RAW_SMBIOS_HEADER_LEN || written > buf.len() {
        return None;
    }
    let table_len = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
    let end = if table_len > 0 {
        RAW_SMBIOS_HEADER_LEN.saturating_add(table_len).min(written)
    } else {
        written
    };
    sbm_parser::mem_hw::parse_smbios_memory(&buf[RAW_SMBIOS_HEADER_LEN..end])
}

#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
pub(crate) fn probe() -> Option<MemoryHardware> {
    None
}

#[cfg(test)]
mod tests {
    #[test]
    fn probe_returns_valid_modules_or_none() {
        if let Some(hw) = super::probe() {
            assert!(!hw.modules.is_empty());
            assert!(hw.modules.iter().all(|m| m.size_bytes > 0));
            if let Some(slots) = hw.total_slots {
                assert!(slots as usize >= hw.modules.len());
            }
        }
    }
}
