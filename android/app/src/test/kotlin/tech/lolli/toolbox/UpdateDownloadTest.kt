package tech.lolli.toolbox

import android.app.DownloadManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateDownloadTest {
    private val root = "https://github.com/lollipopkit/ServerBox/releases/download"

    @Test
    fun acceptsOfficialReleaseApks() {
        for (arch in listOf("arm", "arm64", "amd64")) {
            assertTrue(UpdateDownload.isReleaseAsset("$root/v1.0.2209/ServerBox_v1.0.2209_${arch}.apk"))
        }
    }

    @Test
    fun mapsDownloadManagerStatuses() {
        for (status in listOf(DownloadManager.STATUS_PENDING, DownloadManager.STATUS_RUNNING,
            DownloadManager.STATUS_PAUSED)) {
            assertEquals("running", UpdateDownload.stateFor(status))
        }
        assertEquals("ready", UpdateDownload.stateFor(DownloadManager.STATUS_SUCCESSFUL))
        assertEquals("failed", UpdateDownload.stateFor(DownloadManager.STATUS_FAILED))
        assertEquals("idle", UpdateDownload.stateFor(0))
    }

    @Test
    fun rejectsOtherOriginsAndUnexpectedAssets() {
        val asset = "$root/v1.0.2209/ServerBox_v1.0.2209_arm64.apk"
        for (url in listOf(
            asset.replace("https://", "http://"),
            asset.replace("github.com", "github.com.example.org"),
            asset.replace("github.com", "github.com:443"),
            asset.replace("github.com", "example.org@github.com"),
            asset.replace("lollipopkit", "someone-else"),
            asset.replace("ServerBox_v1.0.2209", "ServerBox_v1.0.2210"),
            asset.replace("arm64.apk", "arm64.apk.exe"),
            asset.replace("arm64.apk", "arm64%2fother.apk"),
            "$asset?extra=1",
            "$asset#file",
            "not a URI",
        )) {
            assertFalse(url, UpdateDownload.isReleaseAsset(url))
        }
    }
}
