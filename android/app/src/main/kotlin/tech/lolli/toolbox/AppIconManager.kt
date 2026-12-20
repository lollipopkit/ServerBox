package tech.lolli.toolbox

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager

internal object AppIconManager {
    const val ICON_CLEAN = "clean"
    const val ICON_BORDERED = "bordered"
    const val ICON_BERRY = "berry"
    const val ICON_LOLLIPOP = "lollipop"

    data class Alias(val id: String, val className: String, val enabledByDefault: Boolean)

    val aliases: List<Alias> = listOf(
        Alias(ICON_CLEAN, "tech.lolli.toolbox.MainActivityDefault", enabledByDefault = true),
        Alias(ICON_BORDERED, "tech.lolli.toolbox.MainActivityBordered", enabledByDefault = false),
        Alias(ICON_BERRY, "tech.lolli.toolbox.MainActivityBerry", enabledByDefault = false),
        Alias(ICON_LOLLIPOP, "tech.lolli.toolbox.MainActivityLollipop", enabledByDefault = false),
    )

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

    private val lock = Any()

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

    fun getCurrent(context: Context): String = synchronized(lock) {
        val pm = context.packageManager
        val pkg = context.packageName
        currentIconId { alias ->
            pm.getComponentEnabledSetting(ComponentName(pkg, alias.className))
        }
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
