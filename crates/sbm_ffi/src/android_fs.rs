//! Android JNI bridge for filesystem primitives not exposed by `android.system.Os`.
//!
//! `LinuxDocumentsProvider` reuses `sbm_fs::rename_no_replace`
//! (`renameat2(RENAME_NOREPLACE)` on Linux/Android) so neither regular renames
//! nor case-only staged renames can overwrite an entry created concurrently.

use std::ffi::OsStr;
use std::io::ErrorKind;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

const RENAME_OK: i32 = 0;
const RENAME_ALREADY_EXISTS: i32 = 1;
const RENAME_FAILED: i32 = 2;
const MAX_PATH_BYTES: usize = 65_536;

fn rename_no_replace_bytes(from: &[u8], to: &[u8]) -> i32 {
    if from.is_empty()
        || to.is_empty()
        || from.len() > MAX_PATH_BYTES
        || to.len() > MAX_PATH_BYTES
        || from.contains(&0)
        || to.contains(&0)
    {
        return RENAME_FAILED;
    }
    let from_path = Path::new(OsStr::from_bytes(from));
    let to_path = Path::new(OsStr::from_bytes(to));
    match sbm_fs::rename_no_replace(from_path, to_path) {
        Ok(()) => RENAME_OK,
        Err(e) if e.kind() == ErrorKind::AlreadyExists => RENAME_ALREADY_EXISTS,
        Err(_) => RENAME_FAILED,
    }
}

#[cfg(target_os = "android")]
unsafe fn read_byte_array(
    env: *mut jni_sys::JNIEnv,
    array: jni_sys::jbyteArray,
) -> Option<Vec<u8>> {
    if env.is_null() || array.is_null() {
        return None;
    }
    // SAFETY: Caller passes a valid JNIEnv* from the ART runtime; we verify
    // non-null pointers and ensure no JNI exception is pending before every
    // JNI call.
    unsafe {
        let vtable = *env;
        if vtable.is_null() {
            return None;
        }
        // Android ART always exposes at least JNI 1.6 (`v1_2` includes 1.1 + 1.2 entries).
        let fns = &(*vtable).v1_2;
        if (fns.ExceptionCheck)(env) {
            return None;
        }
        let len = (fns.GetArrayLength)(env, array);
        if (fns.ExceptionCheck)(env) || len <= 0 || len as usize > MAX_PATH_BYTES {
            return None;
        }
        let mut buf = vec![0u8; len as usize];
        (fns.GetByteArrayRegion)(env, array, 0, len, buf.as_mut_ptr().cast::<jni_sys::jbyte>());
        if (fns.ExceptionCheck)(env) {
            return None;
        }
        Some(buf)
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_tech_lolli_toolbox_linux_NativeFs_nativeRenameNoReplace(
    env: *mut jni_sys::JNIEnv,
    _class: jni_sys::jclass,
    from_utf8: jni_sys::jbyteArray,
    to_utf8: jni_sys::jbyteArray,
) -> jni_sys::jint {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // Short-circuit sequentially so a pending JNI exception while reading
        // `from_utf8` never triggers a second JNI call on `to_utf8`.
        let Some(from) = (unsafe { read_byte_array(env, from_utf8) }) else {
            return RENAME_FAILED;
        };
        let Some(to) = (unsafe { read_byte_array(env, to_utf8) }) else {
            return RENAME_FAILED;
        };
        rename_no_replace_bytes(&from, &to)
    }))
    .unwrap_or(RENAME_FAILED)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn rename_no_replace_bytes_moves_free_target_and_refuses_existing() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a.txt");
        let b = dir.path().join("b.txt");
        let c = dir.path().join("c.txt");
        fs::write(&a, b"alpha").unwrap();
        fs::write(&b, b"beta").unwrap();

        assert_eq!(
            rename_no_replace_bytes(a.as_os_str().as_bytes(), b.as_os_str().as_bytes()),
            RENAME_ALREADY_EXISTS,
        );
        assert_eq!(fs::read(&a).unwrap(), b"alpha");
        assert_eq!(fs::read(&b).unwrap(), b"beta");

        assert_eq!(
            rename_no_replace_bytes(a.as_os_str().as_bytes(), c.as_os_str().as_bytes()),
            RENAME_OK,
        );
        assert!(!a.exists());
        assert_eq!(fs::read(&c).unwrap(), b"alpha");
    }

    #[test]
    fn rename_no_replace_bytes_preserves_utf8_emoji_and_cjk_paths() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("文件_😀.txt");
        let to = dir.path().join("備份_🚀.txt");
        fs::write(&from, b"unicode").unwrap();

        assert_eq!(
            rename_no_replace_bytes(from.as_os_str().as_bytes(), to.as_os_str().as_bytes()),
            RENAME_OK,
        );
        assert!(!from.exists());
        assert_eq!(fs::read(&to).unwrap(), b"unicode");
    }

    #[test]
    fn rename_no_replace_bytes_rejects_invalid_missing_and_oversized_inputs() {
        assert_eq!(rename_no_replace_bytes(b"", b"/tmp/x"), RENAME_FAILED);
        assert_eq!(rename_no_replace_bytes(b"/tmp/x", b""), RENAME_FAILED);
        assert_eq!(rename_no_replace_bytes(b"/tmp/a\0b", b"/tmp/c"), RENAME_FAILED);
        assert_eq!(rename_no_replace_bytes(b"/tmp/a", b"/tmp/c\0d"), RENAME_FAILED);

        let oversized = vec![b'a'; MAX_PATH_BYTES + 1];
        assert_eq!(rename_no_replace_bytes(&oversized, b"/tmp/c"), RENAME_FAILED);
        assert_eq!(rename_no_replace_bytes(b"/tmp/a", &oversized), RENAME_FAILED);

        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("does-not-exist.txt");
        let target = dir.path().join("target.txt");
        assert_eq!(
            rename_no_replace_bytes(missing.as_os_str().as_bytes(), target.as_os_str().as_bytes()),
            RENAME_FAILED,
        );
    }
}
