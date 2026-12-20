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
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_BORDERED))
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_BERRY))
        assertTrue(AppIconManager.isValidId(AppIconManager.ICON_LOLLIPOP))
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
                AppIconManager.ICON_BORDERED -> PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                AppIconManager.ICON_CLEAN -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
                else -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
        }
        assertEquals(AppIconManager.ICON_BORDERED, id)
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
            if (alias.id == AppIconManager.ICON_BORDERED || alias.id == AppIconManager.ICON_LOLLIPOP) {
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
        val plan = AppIconManager.planTransition(AppIconManager.ICON_BORDERED) { alias ->
            when (alias.id) {
                AppIconManager.ICON_CLEAN -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED_USER
                AppIconManager.ICON_LOLLIPOP -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED_UNTIL_USED
                else -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            }
        }!!
        assertEquals(1, plan.size)
        assertEquals(AppIconManager.ICON_BORDERED, plan[0].alias.id)
        assertTrue(plan[0].enabled)
    }

    @Test
    fun transitionSkipsWhenAlreadySoleActiveAlias() {
        val plan = AppIconManager.planTransition(AppIconManager.ICON_BORDERED) { alias ->
            if (alias.id == AppIconManager.ICON_BORDERED) {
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
            AppIconManager.ICON_BORDERED to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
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
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, states[AppIconManager.ICON_BORDERED])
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
    fun concurrentApplySerializesAndLeavesSingleEnabledAlias() {
        val states = mutableMapOf(
            AppIconManager.ICON_CLEAN to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BORDERED to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_BERRY to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
            AppIconManager.ICON_LOLLIPOP to PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
        )
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val executor = Executors.newFixedThreadPool(2)
        try {
            val f1 = executor.submit<Boolean> {
                AppIconManager.applyWithRollback(
                    targetId = AppIconManager.ICON_BERRY,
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
}
