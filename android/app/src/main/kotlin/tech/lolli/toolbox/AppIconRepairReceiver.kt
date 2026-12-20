package tech.lolli.toolbox

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Restores a valid launcher `activity-alias` after an app update if the
 * previously enabled alias was removed or renamed.
 */
class AppIconRepairReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val pendingResult = goAsync()
        val appContext = context.applicationContext
        AppIconManager.runSerialized {
            try {
                AppIconManager.ensureActiveAlias(appContext)
            } catch (e: Exception) {
                android.util.Log.w("AppIconRepairReceiver", "Failed to repair app icon: ${e.message}")
            } finally {
                pendingResult.finish()
            }
        }
    }
}
