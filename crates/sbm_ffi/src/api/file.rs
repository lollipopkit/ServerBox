//! Filesystem operations whose guarantees are not exposed by `dart:io`.

use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind};

/// Copies `source` into a newly created `destination` without following an
/// existing destination symlink or replacing any existing entry.
///
/// The exclusive create and all writes use the same file descriptor. Returns
/// `false` when another entry already owns the destination name.
pub fn copy_file_exclusive(source: String, destination: String) -> Result<bool, String> {
    copy_file_exclusive_impl(&source, &destination).map_err(|error| error.to_string())
}

/// What stopped [`rename_no_replace`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RenameRefusal {
    /// Something is at the destination; nothing was moved.
    Exists,
    /// The OS refused for another reason, said by `code`.
    Os,
}

/// [`rename_no_replace`]'s failure, with the OS error code (errno, or a
/// Windows error) when there is one, so the caller branches on it rather
/// than on `message`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenameNoReplaceError {
    pub refusal: RenameRefusal,
    pub code: Option<i32>,
    pub message: String,
}

/// Renames `from` to `to` unless anything is at `to`, decided atomically: see
/// `sbm_fs::rename_no_replace`.
pub fn rename_no_replace(from: String, to: String) -> Result<(), RenameNoReplaceError> {
    sbm_fs::rename_no_replace(from.as_ref(), to.as_ref()).map_err(|e| RenameNoReplaceError {
        refusal: if e.kind() == ErrorKind::AlreadyExists { RenameRefusal::Exists } else { RenameRefusal::Os },
        code: e.raw_os_error(),
        message: e.to_string(),
    })
}

fn copy_file_exclusive_impl(source: &str, destination: &str) -> io::Result<bool> {
    let mut input = File::open(source)?;
    let metadata = input.metadata()?;
    let mut open_opts = OpenOptions::new();
    open_opts.write(true).create_new(true);
    #[cfg(unix)]
    let mode = {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        // Create with the source's regular permission bits (stripping
        // setuid/setgid/sticky) so restrictive files such as 0600 are never
        // briefly exposed with default umask permissions.
        let mode = metadata.permissions().mode() & 0o777;
        open_opts.mode(mode);
        mode
    };
    let mut output = match open_opts.open(destination) {
        Ok(file) => file,
        Err(error) if error.kind() == ErrorKind::AlreadyExists => return Ok(false),
        Err(error) => return Err(error),
    };

    let finish = (|| -> io::Result<()> {
        io::copy(&mut input, &mut output)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            output.set_permissions(fs::Permissions::from_mode(mode))?;
        }
        output.sync_all()?;
        #[cfg(not(unix))]
        output.set_permissions(metadata.permissions())?;
        Ok(())
    })();

    if let Err(error) = finish {
        drop(output);
        let _ = fs::remove_file(destination);
        return Err(error);
    }

    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn test_dir(name: &str) -> PathBuf {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock should be after Unix epoch")
            .as_nanos();
        std::env::temp_dir().join(format!("serverbox-{name}-{}-{nonce}", std::process::id()))
    }

    #[test]
    fn copies_to_a_new_destination_without_replacing_it() {
        let root = test_dir("exclusive-copy");
        fs::create_dir(&root).unwrap();
        let source = root.join("source");
        let destination = root.join("destination");
        fs::write(&source, b"legacy").unwrap();

        assert!(
            copy_file_exclusive_impl(source.to_str().unwrap(), destination.to_str().unwrap())
                .unwrap()
        );
        assert_eq!(fs::read(&destination).unwrap(), b"legacy");

        fs::write(&source, b"new").unwrap();
        assert!(
            !copy_file_exclusive_impl(source.to_str().unwrap(), destination.to_str().unwrap())
                .unwrap()
        );
        assert_eq!(fs::read(&destination).unwrap(), b"legacy");
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn rejects_an_existing_destination_symlink() {
        use std::os::unix::fs::symlink;

        let root = test_dir("exclusive-copy-symlink");
        fs::create_dir(&root).unwrap();
        let source = root.join("source");
        let victim = root.join("victim");
        let destination = root.join("destination");
        fs::write(&source, b"legacy").unwrap();
        fs::write(&victim, b"keep").unwrap();
        symlink(&victim, &destination).unwrap();

        assert!(
            !copy_file_exclusive_impl(source.to_str().unwrap(), destination.to_str().unwrap())
                .unwrap()
        );
        assert_eq!(fs::read(&victim).unwrap(), b"keep");
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn preserves_regular_permission_bits_without_special_bits() {
        use std::os::unix::fs::PermissionsExt;

        let root = test_dir("exclusive-copy-perms");
        fs::create_dir(&root).unwrap();
        let source = root.join("secret");
        let destination = root.join("secret-copy");
        fs::write(&source, b"private").unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o600)).unwrap();

        assert!(
            copy_file_exclusive_impl(source.to_str().unwrap(), destination.to_str().unwrap())
                .unwrap()
        );
        let dest_mode = fs::metadata(&destination).unwrap().permissions().mode() & 0o7777;
        assert_eq!(dest_mode, 0o600);

        // Executable scripts keep their execute bits too.
        let script = root.join("run.sh");
        let script_copy = root.join("run-copy.sh");
        fs::write(&script, b"#!/bin/sh\n").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o750)).unwrap();
        assert!(
            copy_file_exclusive_impl(script.to_str().unwrap(), script_copy.to_str().unwrap())
                .unwrap()
        );
        let script_mode = fs::metadata(&script_copy).unwrap().permissions().mode() & 0o7777;
        assert_eq!(script_mode, 0o750);

        fs::remove_dir_all(root).unwrap();
    }
}
