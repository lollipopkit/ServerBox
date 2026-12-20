package tech.lolli.toolbox

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

internal object AppIconManager {
    const val ICON_CLEAN = "clean"
    const val ICON_PRIDE = "pride"
    const val ICON_BERRY = "berry"
    const val ICON_LOLLIPOP = "lollipop"

    private const val PREFS_NAME = "app_icon"
    private const val KEY_PENDING = "pending"

    data class Alias(val id: String, val className: String, val enabledByDefault: Boolean)

    val aliases: List<Alias> = listOf(
        Alias(ICON_CLEAN, "tech.lolli.toolbox.MainActivityDefault", enabledByDefault = true),
        Alias(ICON_PRIDE, "tech.lolli.toolbox.MainActivityPride", enabledByDefault = false),
        Alias(ICON_BERRY, "tech.lolli.toolbox.MainActivityBerry", enabledByDefault = false),
        Alias(ICON_LOLLIPOP, "tech.lolli.toolbox.MainActivityLollipop", enabledByDefault = false),
    )

    private val lock = Any()
    private val executor = Executors.newSingleThreadExecutor()
    private var startedActivityCount = 0

    fun runSerialized(task: () -> Unit) {
        try {
            executor.execute(task)
        } catch (_: RejectedExecutionException) {
            // Process is shutting down.
        }
    }

    /**
     * Synchronizes foreground visibility under [lock] so [applyPending] cannot
     * observe a stale zero count and disable an alias after `onStart` returns.
     */
    fun onActivityStarted() {
        synchronized(lock) {
            startedActivityCount += 1
        }
    }

    fun onActivityStopped(context: Context, isChangingConfigurations: Boolean) {
        val shouldApply = synchronized(lock) {
            if (startedActivityCount > 0) startedActivityCount -= 1
            !isChangingConfigurations && startedActivityCount == 0
        }
        if (shouldApply) {
            val appContext = context.applicationContext
            runSerialized {
                try {
                    applyPending(appContext)
                } catch (e: Exception) {
                    android.util.Log.w("AppIconManager", "Failed to apply pending app icon: ${e.message}")
                }
            }
        }
    }

    fun isValidId(id: String): Boolean = aliases.any { it.id == id }

    internal fun currentIconId(stateOf: (Alias) -> Int): String {
        val explicit = aliases.firstOrNull { stateOf(it) == PackageManager.COMPONENT_ENABLED_STATE_ENABLED }
        if (explicit != null) return explicit.id
        val defaultActive = aliases.firstOrNull {
            it.enabledByDefault && stateOf(it) == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
        }
        return defaultActive?.id ?: ICON_CLEAN
    }

    internal data class Transition(val alias: Alias, val enabled: Boolean)

    /**
     * Returns state updates that enable [targetId] before disabling the other
     * aliases so the app never transiently has zero launcher entries.
     */
    internal fun planTransition(targetId: String, stateOf: (Alias) -> Int): List<Transition>? {
        val target = aliases.firstOrNull { it.id == targetId } ?: return null
        val targetEnabled = isAliasEnabled(target, stateOf(target))
        val othersToDisable = aliases.filter { it.id != targetId && isAliasEnabled(it, stateOf(it)) }
        if (targetEnabled && othersToDisable.isEmpty()) return emptyList()
        val updates = ArrayList<Transition>(1 + othersToDisable.size)
        if (!targetEnabled) {
            updates.add(Transition(target, enabled = true))
        }
        for (other in othersToDisable) {
            updates.add(Transition(other, enabled = false))
        }
        return updates
    }

    private fun isAliasEnabled(alias: Alias, state: Int): Boolean = when (state) {
        PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
        PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
        PackageManager.COMPONENT_ENABLED_STATE_DISABLED_USER,
        PackageManager.COMPONENT_ENABLED_STATE_DISABLED_UNTIL_USED -> false
        PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> alias.enabledByDefault
        else -> alias.enabledByDefault
    }

    /**
     * Applies [planTransition] under [lock] with best-effort rollback so
     * concurrent calls or partial failures never leave two aliases enabled.
     */
    internal fun applyWithRollback(
        targetId: String,
        getState: (Alias) -> Int,
        setState: (Alias, Int) -> Unit,
    ): Boolean = synchronized(lock) {
        val previous = aliases.associateWith(getState)
        val plan = planTransition(targetId) { previous.getValue(it) } ?: return@synchronized false
        val applied = ArrayList<Alias>(plan.size)
        try {
            for (step in plan) {
                val state = if (step.enabled) {
                    PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                } else {
                    PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                }
                setState(step.alias, state)
                applied.add(step.alias)
            }
        } catch (e: Throwable) {
            for (alias in applied.asReversed()) {
                try {
                    setState(alias, previous.getValue(alias))
                } catch (_: Throwable) {
                    // Best-effort rollback only; rethrow the original failure.
                }
            }
            throw e
        }
        true
    }

    enum class QueueResult { INVALID, CLEARED, QUEUED }

    internal fun queuePendingWith(
        targetId: String,
        getState: (Alias) -> Int,
        writePending: (String?) -> Unit,
    ): QueueResult = synchronized(lock) {
        if (!isValidId(targetId)) return@synchronized QueueResult.INVALID
        val active = currentIconId(getState)
        if (targetId == active) {
            writePending(null)
            QueueResult.CLEARED
        } else {
            writePending(targetId)
            QueueResult.QUEUED
        }
    }

    internal fun applyPendingWith(
        getState: (Alias) -> Int,
        readPending: () -> String?,
        setState: (Alias, Int) -> Unit,
        writePending: (String?) -> Unit,
        shouldApply: () -> Boolean = { true },
    ): Boolean = synchronized(lock) {
        val pending = readPending() ?: return@synchronized false
        if (!isValidId(pending)) {
            writePending(null)
            return@synchronized false
        }
        if (!shouldApply()) return@synchronized false
        val ok = applyWithRollback(pending, getState, setState)
        if (ok) {
            writePending(null)
        }
        ok
    }

    internal fun ensureActiveAliasWith(
        getState: (Alias) -> Int,
        readPending: () -> String?,
        setState: (Alias, Int) -> Unit,
        writePending: (String?) -> Unit,
    ): Boolean = synchronized(lock) {
        val anyEnabled = aliases.any { alias -> isAliasEnabled(alias, getState(alias)) }
        if (anyEnabled) return@synchronized false
        val pending = readPending()
        if (pending != null && isValidId(pending)) {
            val target = aliases.first { it.id == pending }
            setState(target, PackageManager.COMPONENT_ENABLED_STATE_ENABLED)
            writePending(null)
        } else {
            if (pending != null) {
                writePending(null)
            }
            val defaultAlias = aliases.first { it.enabledByDefault }
            setState(defaultAlias, PackageManager.COMPONENT_ENABLED_STATE_ENABLED)
        }
        true
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun writePending(sharedPrefs: android.content.SharedPreferences, pending: String?) {
        val editor = sharedPrefs.edit()
        if (pending == null) editor.remove(KEY_PENDING)
        else editor.putString(KEY_PENDING, pending)
        check(editor.commit()) { "Failed to persist pending app icon" }
    }

    fun getCurrent(context: Context): String = synchronized(lock) {
        val sharedPrefs = prefs(context)
        val pending = sharedPrefs.getString(KEY_PENDING, null)
        if (pending != null) {
            if (isValidId(pending)) return@synchronized pending
            writePending(sharedPrefs, null)
        }
        val pm = context.packageManager
        val pkg = context.packageName
        currentIconId { alias ->
            pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
        }
    }

    /**
     * Records [targetId] to be applied on background transition (`onStop`).
     * Disabling the launching `activity-alias` while visible causes Android
     * (especially Pixel Launcher on API 34+) to immediately close the task.
     */
    fun queue(context: Context, targetId: String): QueueResult {
        val pm = context.packageManager
        val pkg = context.packageName
        val sharedPrefs = prefs(context)
        return queueAndApplyIfBackgroundWith(
            targetId = targetId,
            getState = { alias ->
                pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
            },
            readPending = { sharedPrefs.getString(KEY_PENDING, null) },
            setState = { alias, state ->
                pm.setComponentEnabledSetting(
                    ComponentName(pkg, alias.className),
                    state,
                    PackageManager.DONT_KILL_APP,
                )
            },
            writePending = { pending -> writePending(sharedPrefs, pending) },
            isBackgrounded = { startedActivityCount == 0 },
        )
    }

    internal fun queueAndApplyIfBackgroundWith(
        targetId: String,
        getState: (Alias) -> Int,
        readPending: () -> String?,
        setState: (Alias, Int) -> Unit,
        writePending: (String?) -> Unit,
        isBackgrounded: () -> Boolean,
    ): QueueResult = synchronized(lock) {
        val status = queuePendingWith(targetId, getState, writePending)
        if (status == QueueResult.QUEUED && isBackgrounded()) {
            applyPendingWith(
                getState = getState,
                readPending = readPending,
                setState = setState,
                writePending = writePending,
                shouldApply = isBackgrounded,
            )
        }
        status
    }

    fun applyPending(context: Context): Boolean {
        val pm = context.packageManager
        val pkg = context.packageName
        val sharedPrefs = prefs(context)
        return applyPendingWith(
            getState = { alias ->
                pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
            },
            readPending = { sharedPrefs.getString(KEY_PENDING, null) },
            setState = { alias, state ->
                pm.setComponentEnabledSetting(
                    ComponentName(pkg, alias.className),
                    state,
                    PackageManager.DONT_KILL_APP,
                )
            },
            writePending = { pending -> writePending(sharedPrefs, pending) },
            shouldApply = { startedActivityCount == 0 },
        )
    }

    fun ensureActiveAlias(context: Context): Boolean {
        val pm = context.packageManager
        val pkg = context.packageName
        val sharedPrefs = prefs(context)
        return ensureActiveAliasWith(
            getState = { alias ->
                pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
            },
            readPending = { sharedPrefs.getString(KEY_PENDING, null) },
            setState = { alias, state ->
                pm.setComponentEnabledSetting(
                    ComponentName(pkg, alias.className),
                    state,
                    PackageManager.DONT_KILL_APP,
                )
            },
            writePending = { pending -> writePending(sharedPrefs, pending) },
        )
    }

    fun apply(context: Context, targetId: String): Boolean {
        val pm = context.packageManager
        val pkg = context.packageName
        return applyWithRollback(
            targetId = targetId,
            getState = { alias ->
                pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
            },
            setState = { alias, state ->
                pm.setComponentEnabledSetting(
                    ComponentName(pkg, alias.className),
                    state,
                    PackageManager.DONT_KILL_APP,
                )
            },
        )
    }
}
