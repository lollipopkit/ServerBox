package tech.lolli.toolbox.linux

import android.util.Log
import androidx.annotation.Keep

/**
 * JNI bridge to `sbm_fs::rename_no_replace` in `libsbm_ffi.so`
 * (`renameat2(RENAME_NOREPLACE)` on Linux/Android).
 *
 * Loaded lazily on the first rename so read-only SAF browsing never loads the
 * native library. UTF-8 byte arrays are passed instead of JNI strings so
 * supplementary Unicode characters in filenames are never corrupted by
 * Modified UTF-8 encoding.
 */
@Keep
internal object NativeFs {
    private const val TAG = "NativeFs"

    const val RENAME_OK = 0
    const val RENAME_ALREADY_EXISTS = 1
    const val RENAME_FAILED = 2

    private val loaded: Boolean by lazy {
        try {
            System.loadLibrary("sbm_ffi")
            true
        } catch (e: UnsatisfiedLinkError) {
            Log.e(TAG, "Failed to load sbm_ffi for atomic renameNoReplace", e)
            false
        }
    }

    fun renameNoReplace(fromPath: String, toPath: String): Int? {
        if (!loaded) return null
        return try {
            nativeRenameNoReplace(
                fromPath.toByteArray(Charsets.UTF_8),
                toPath.toByteArray(Charsets.UTF_8),
            )
        } catch (e: UnsatisfiedLinkError) {
            Log.e(TAG, "Missing nativeRenameNoReplace symbol in sbm_ffi", e)
            null
        }
    }

    @Keep
    @JvmStatic
    private external fun nativeRenameNoReplace(fromUtf8: ByteArray, toUtf8: ByteArray): Int
}
