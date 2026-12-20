package tech.lolli.toolbox

import android.content.pm.PackageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class AppIconManagerTest {
    @Test
    fun validIdsMatchKnownAliases() {
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_CLEAN))
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_PRIDE))
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_BERRY))
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_LOLLIPOP))
        assertFalse(AppIconManager.isValidId("bordered"))
        assertFalse(AppIconManager.isValidId("unknown"))
        assertFalse(AppIconManager.isValidId(""))
    }

    @Test
    fun defaultComponentStatesResolveToClean() {
        val id = AppIconManager.currentIconId { PackageManager.COMPONENT_ENABLED_STATE_DEFAULT }
        assertEquals(AppIconManager.ICON_CLEAN, id)
    }

    @Test
    fun explicitEnabledAliasWinsOverDefault() {
        val id = AppIconManager.currentIconId { alias ->
            when (alias.id) {
                AppIconManager.ICON_PRIDE -> PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                AppIconManager.ICON_CLEAN -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
                else -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
        }
        assertEquals(AppIconManager.ICON_PRIDE, id)
    }

    @Test
    fun allDisabledFallsBackToClean() {
        val id = AppIconManager.currentIconId { PackageManager.COMPONENT_ENABLED_STATE_DISABLED }
        assertEquals(AppIconManager.ICON_CLEAN, id)
    }

    @Test
    fun transitionEnablesTargetBeforeDisablingActiveAliases() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_LOLLIPOP) {
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
        }!!
        assertEquals(2, plan.size)
        assertEquals(AppIconManager.ICON_LOLLIPOP, plan[0].alias.id)
        assertTrue(plan[0].enabled)
        assertEquals(AppIconManager.ICON_CLEAN, plan[1].alias.id)
        assertFalse(plan[1].enabled)
    }

    @Test
    fun transitionBackToCleanDisablesOtherEnabledAliases() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_CLEAN) { alias ->
            if (alias.id == AppIconManager.ICON_PRIDE || alias.id == AppIconManager.ICON_LOLLIPOP) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
        }!!
        assertEquals(3, plan.size)
        assertEquals(AppIconManager.ICON_CLEAN, plan[0].alias.id)
        assertTrue(plan[0].enabled)
        assertFalse(plan[1].enabled)
        assertFalse(plan[2].enabled)
    }

    @Test
    fun transitionTreatsUserAndUntilUsedDisabledAsInactive() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_PRIDE) { alias ->
            when (alias.id) {
                AppIconManager.ICON_CLEAN -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED_USER
                AppIconManager.ICON_LOLLIPOP -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED_UNTIL_USED
                else -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            }
        }!!
        assertEquals(1, plan.size)
        assertEquals(AppIconManager.ICON_PRIDE, plan[0].alias.id)
        assertTrue(plan[0].enabled)
    }

    @Test
    fun transitionSkipsWhenAlreadySoleActiveAlias() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_PRIDE) { alias ->
            if (alias.id == AppIconManager.ICON_PRIDE) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
        }!!
        assertTrue(plan.isEmpty())
    }

    @Test
    fun transitionRejectsUnknownId() {
        val plan = AppIconManager.planTransition("invalid") {
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
        }
        assertNull(plan)
    }

    @Test
    fun applyRollsBackPreviousStateOnPartialFailure() {
        val states = mutableMapOf(
            AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_PRIDE to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BERRY to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
        )
        var calls = 0
        try {
            AppIconManager.applyWithRollback(
                targetId = AppIconManager.ICON_LOLLIPOP,
                getState = { states.getValue(it.id) },
                setState = { alias, state ->
                    calls += 1
                    if (calls == 2) throw SecurityException("simulated failure")
                    states[alias.id] = state
                },
            )
            fail("Expected SecurityException")
        } catch (_: SecurityException) {
        }
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_CLEAN])
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_PRIDE])
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_BERRY])
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_LOLLIPOP])
    }

    @Test
    fun berryAliasSwitchesCleanlyFromDefault() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_BERRY) {
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
        }!!
        assertEquals(2, plan.size)
        assertEquals(AppIconManager.ICON_BERRY, plan[0].alias.id)
        assertTrue(plan[0].enabled)
        assertEquals(AppIconManager.ICON_CLEAN, plan[1].alias.id)
        assertFalse(plan[1].enabled)
    }

    @Test
    fun prideAliasSwitchesCleanlyFromDefault() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_PRIDE) {
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
        }!!
        assertEquals(2, plan.size)
        assertEquals(AppIconManager.ICON_PRIDE, plan[0].alias.id)
        assertTrue(plan[0].enabled)
        assertEquals(AppIconManager.ICON_CLEAN, plan[1].alias.id)
        assertFalse(plan[1].enabled)
    }

    @Test
    fun concurrentApplySerializesAndLeavesSingleEnabledAlias() {
        val states = mutableMapOf(
            AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_PRIDE to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BERRY to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
        )
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val executor = Executors.newFixedThreadPool(2)
        try {
            val f1 = executor.submit<Boolean> {
                AppIconManager.applyWithRollback(
                    targetId = AppIconManager.ICON_PRIDE,
                    getState = { states.getValue(it.id) },
                    setState = { alias, state ->
                        if (firstEntered.count > 0) {
                            firstEntered.countDown()
                            releaseFirst.await(2, TimeUnit.SECONDS)
                        }
                        states[alias.id] = state
                    },
                )
            }
            assertTrue(firstEntered.await(2, TimeUnit.SECONDS))
            val f2 = executor.submit<Boolean> {
                AppIconManager.applyWithRollback(
                    targetId = AppIconManager.ICON_LOLLIPOP,
                    getState = { states.getValue(it.id) },
                    setState = { alias, state -> states[alias.id] = state },
                )
            }
            // Wait briefly so the second caller blocks on the lock before releasing the first.
            Thread.sleep(50)
            releaseFirst.countDown()
            assertTrue(f1.get(5, TimeUnit.SECONDS))
            assertTrue(f2.get(5, TimeUnit.SECONDS))
        } finally {
            executor.shutdownNow()
        }
        val active = AppIconManager.aliases.filter { alias ->
            val st = states.getValue(alias.id)
            st == PackageManager.COMPONENT_ENABLED_STATE_ENABLED ||
                (st == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT && alias.enabledByDefault)
        }
        assertEquals(1, active.size)
        assertEquals(AppIconManager.ICON_LOLLIPOP, active[0].id)
    }

    @Test
    fun queuePendingClearsWhenSelectingActiveAlias() {
        var stored: String? = AppIconManager.ICON_PRIDE
        assertEquals(
            AppIconManager.QueueResult.CLEARED,
            AppIconManager.queuePendingWith(
                targetId = AppIconManager.ICON_CLEAN,
                getState = { PackageManager.COMPONENT_ENABLED_STATE_DEFAULT },
                writePending = { stored = it },
            ),
        )
        assertNull(stored)
    }

    @Test
    fun queuePendingStoresAlternateAndRejectsInvalid() {
        var stored: String? = null
        assertEquals(
            AppIconManager.QueueResult.QUEUED,
            AppIconManager.queuePendingWith(
                targetId = AppIconManager.ICON_PRIDE,
                getState = { PackageManager.COMPONENT_ENABLED_STATE_DEFAULT },
                writePending = { stored = it },
            ),
        )
        assertEquals(AppIconManager.ICON_PRIDE, stored)

        assertEquals(
            AppIconManager.QueueResult.INVALID,
            AppIconManager.queuePendingWith(
                targetId = "invalid",
                getState = { PackageManager.COMPONENT_ENABLED_STATE_DEFAULT },
                writePending = { stored = it },
            ),
        )
        assertEquals(AppIconManager.ICON_PRIDE, stored)
    }

    @Test
    fun applyPendingSkipsWhenForegroundClearsInvalidAndPreservesOnFailure() {
        val states = mutableMapOf(
            AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_PRIDE to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BERRY to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
        )
        var pending: String? = "invalid"
        assertFalse(
            AppIconManager.applyPendingWith(
                getState = { states.getValue(it.id) },
                readPending = { pending },
                setState = { alias, state -> states[alias.id] = state },
                writePending = { pending = it },
            ),
        )
        assertNull(pending)

        pending = AppIconManager.ICON_PRIDE
        assertFalse(
            AppIconManager.applyPendingWith(
                getState = { states.getValue(it.id) },
                readPending = { pending },
                setState = { alias, state -> states[alias.id] = state },
                writePending = { pending = it },
                shouldApply = { false },
            ),
        )
        assertEquals(AppIconManager.ICON_PRIDE, pending)

        try {
            AppIconManager.applyPendingWith(
                getState = { states.getValue(it.id) },
                readPending = { pending },
                setState = { _, _ -> throw SecurityException("boom") },
                writePending = { pending = it },
            )
            fail("Expected SecurityException")
        } catch (_: SecurityException) {
        }
        assertEquals(AppIconManager.ICON_PRIDE, pending)

        assertTrue(
            AppIconManager.applyPendingWith(
                getState = { states.getValue(it.id) },
                readPending = { pending },
                setState = { alias, state -> states[alias.id] = state },
                writePending = { pending = it },
            ),
        )
        assertNull(pending)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_ENABLED, states[AppIconManager.ICON_PRIDE])
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DISABLED, states[AppIconManager.ICON_CLEAN])
    }

    @Test
    fun ensureActiveAliasEnablesPendingOrDefaultWhenAllDisabled() {
        val updates = mutableListOf<Pair<String, Int>>()
        var pending: String? = AppIconManager.ICON_LOLLIPOP
        val repairedPending = AppIconManager.ensureActiveAliasWith(
            getState = { PackageManager.COMPONENT_ENABLED_STATE_DISABLED },
            readPending = { pending },
            setState = { alias, state -> updates.add(alias.id to state) },
            writePending = { pending = it },
        )
        assertTrue(repairedPending)
        assertNull(pending)
        assertEquals(
            listOf(AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_ENABLED),
            updates,
        )

        updates.clear()
        pending = null
        val repairedDefault = AppIconManager.ensureActiveAliasWith(
            getState = { PackageManager.COMPONENT_ENABLED_STATE_DISABLED },
            readPending = { pending },
            setState = { alias, state -> updates.add(alias.id to state) },
            writePending = { pending = it },
        )
        assertTrue(repairedDefault)
        assertEquals(
            listOf(AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_ENABLED),
            updates,
        )
    }

    @Test
    fun queueAndApplyIfBackgroundAppliesOnlyWhenStopped() {
        val states = mutableMapOf(
            AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_PRIDE to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BERRY to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
        )
        var pending: String? = null

        val fgStatus = AppIconManager.queueAndApplyIfBackgroundWith(
            targetId = AppIconManager.ICON_PRIDE,
            getState = { states.getValue(it.id) },
            readPending = { pending },
            setState = { alias, state -> states[alias.id] = state },
            writePending = { pending = it },
            isBackgrounded = { false },
        )
        assertEquals(AppIconManager.QueueResult.QUEUED, fgStatus)
        assertEquals(AppIconManager.ICON_PRIDE, pending)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_CLEAN])

        val bgStatus = AppIconManager.queueAndApplyIfBackgroundWith(
            targetId = AppIconManager.ICON_LOLLIPOP,
            getState = { states.getValue(it.id) },
            readPending = { pending },
            setState = { alias, state -> states[alias.id] = state },
            writePending = { pending = it },
            isBackgrounded = { true },
        )
        assertEquals(AppIconManager.QueueResult.QUEUED, bgStatus)
        assertNull(pending)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_ENABLED, states[AppIconManager.ICON_LOLLIPOP])
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DISABLED, states[AppIconManager.ICON_CLEAN])
    }
}
