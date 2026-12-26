package tech.lolli.toolbox

import android.app.DownloadManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import java.io.File
import java.net.URI

/** The system owns the transfer, including its notification and retries, even
 * when the update sheet closes or the Flutter engine is stopped. */
internal object UpdateDownload {
    private const val PREFS = "app_update_download"
    private const val APK_TYPE = "application/vnd.android.package-archive"
    private val assetPath = Regex(
        "/lollipopkit/ServerBox/releases/download/v1\\.0\\.(\\d+)/ServerBox_v1\\.0\\.\\1_(arm64|arm|amd64)\\.apk",
    )

    // Never turn the method channel into a general-purpose APK downloader.
    internal fun isReleaseAsset(url: String): Boolean = try {
        val uri = URI(url)
        uri.scheme == "https" && uri.host == "github.com" &&
            uri.port == -1 && uri.userInfo == null && uri.query == null &&
            uri.fragment == null && assetPath.matches(uri.rawPath)
    } catch (_: Exception) {
        false
    }

    private fun manager(context: Context) =
        context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    // Store installs should continue to use their own update mechanism.
    @Suppress("DEPRECATION")
    fun supported(context: Context): Boolean {
        val installer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            context.packageManager.getInstallSourceInfo(context.packageName).installingPackageName
        } else {
            context.packageManager.getInstallerPackageName(context.packageName)
        }
        return installer !in setOf("com.android.vending", "org.fdroid.fdroid", "org.fdroid.basic", "com.aurora.store")
    }

    internal fun stateFor(status: Int): String = when (status) {
        DownloadManager.STATUS_SUCCESSFUL -> "ready"
        DownloadManager.STATUS_FAILED -> "failed"
        DownloadManager.STATUS_PENDING, DownloadManager.STATUS_RUNNING,
        DownloadManager.STATUS_PAUSED -> "running"
        else -> "idle"
    }

    private fun downloadState(context: Context, id: Long): Map<String, Any> {
        if (id < 0) return mapOf("state" to "idle")
        manager(context).query(DownloadManager.Query().setFilterById(id))?.use { cursor ->
            if (!cursor.moveToFirst()) return mapOf("state" to "idle")
            fun read(column: String) = cursor.getLong(cursor.getColumnIndexOrThrow(column))
            val state = stateFor(read(DownloadManager.COLUMN_STATUS).toInt())
            return mapOf(
                "state" to state,
                "received" to read(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR),
                "total" to read(DownloadManager.COLUMN_TOTAL_SIZE_BYTES),
            )
        }
        return mapOf("state" to "idle")
    }

    fun status(context: Context, url: String): Map<String, Any> {
        if (!supported(context) || !isReleaseAsset(url)) return mapOf("state" to "unavailable")
        val prefs = prefs(context)
        val state = downloadState(context, prefs.getLong("id", -1))
        if (prefs.getString("url", null) == url) return state
        return mapOf("state" to if (state["state"] == "running") "busy" else "idle")
    }

    @Synchronized
    fun start(context: Context, url: String): Boolean {
        if (!supported(context) || !isReleaseAsset(url)) return false
        val prefs = prefs(context)
        val manager = manager(context)
        val existing = prefs.getLong("id", -1)
        val state = downloadState(context, existing)["state"]
        if (state == "running") return prefs.getString("url", null) == url
        if (state == "ready" && prefs.getString("url", null) == url) return true
        if (existing >= 0) manager.remove(existing)
        val filename = Uri.parse(url).lastPathSegment ?: return false
        val request = DownloadManager.Request(Uri.parse(url))
            .setTitle(filename)
            .setMimeType(APK_TYPE)
            .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
            .setDestinationInExternalFilesDir(context, Environment.DIRECTORY_DOWNLOADS, filename)
            .setAllowedOverRoaming(false)
        val id = manager.enqueue(request)
        prefs.edit().putLong("id", id).putString("url", url).apply()
        return true
    }

    @Synchronized
    fun cancel(context: Context, url: String) {
        val prefs = prefs(context)
        if (prefs.getString("url", null) != url) return
        val id = prefs.getLong("id", -1)
        if (id >= 0) manager(context).remove(id)
        prefs.edit().clear().apply()
    }

    /** Only the user may start installation. Android verifies the APK
     * signature and requires confirmation before replacing the running app. */
    fun install(context: Context, url: String): Boolean {
        if (status(context, url)["state"] != "ready") return false
        val uri = manager(context).getUriForDownloadedFile(prefs(context).getLong("id", -1))
            ?: return false
        val filename = Uri.parse(url).lastPathSegment ?: return false
        val directory = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: return false
        val file = File(directory, filename)
        // Check that the downloaded archive really replaces this app, rather
        // than opening some other package or an older version in the installer.
        @Suppress("DEPRECATION")
        val archive = context.packageManager.getPackageArchiveInfo(file.absolutePath, 0) ?: return false
        @Suppress("DEPRECATION")
        val installed = context.packageManager.getPackageInfo(context.packageName, 0)
        @Suppress("DEPRECATION")
        val newer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            archive.longVersionCode > installed.longVersionCode
        } else {
            archive.versionCode > installed.versionCode
        }
        if (archive.packageName != context.packageName || !newer) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()) {
            context.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}")))
            // The user must explicitly tap Install again after permitting it.
            return true
        }
        context.startActivity(Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, APK_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        })
        return true
    }
}
