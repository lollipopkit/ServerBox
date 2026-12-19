package tech.lolli.toolbox.incoming

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.util.concurrent.TimeUnit

class IncomingFilesTest {
    @Test
    fun sanitizeKeepsOneSegment() {
        assertEquals("passwd", IncomingFiles.sanitize("../../etc/passwd"))
        assertEquals("evil.txt", IncomingFiles.sanitize("C:\\dir\\evil.txt"))
        assertEquals("ab", IncomingFiles.sanitize("a\u0000b"))
        assertEquals("file", IncomingFiles.sanitize(".."))
        assertEquals("file", IncomingFiles.sanitize("."))
        assertEquals("file", IncomingFiles.sanitize("  "))
        assertEquals("file", IncomingFiles.sanitize(null))
        assertEquals("report.pdf", IncomingFiles.sanitize("report.pdf"))
    }

    @Test
    fun sanitizeStripsControlAndBidiCharacters() {
        assertEquals(
            "report.pdf",
            IncomingFiles.sanitize("rep\u202Eort\u2066\u2069\u061C\u200E\u200F\u2028\u2029\uFEFF\u0085.pdf"),
        )
        assertEquals("file", IncomingFiles.sanitize("\u202A\u202B\u009F\u007F\u0001"))
    }

    @Test
    fun sanitizeCutsLongNamesBeforeTheExtensionWithoutSplittingSurrogates() {
        val name = IncomingFiles.sanitize("文".repeat(200) + ".tar.gz")
        assertTrue(name.toByteArray(Charsets.UTF_8).size <= 255)
        assertTrue(name.endsWith(".gz"))

        val emojiName = IncomingFiles.sanitize("😀".repeat(80) + ".png")
        assertTrue(emojiName.toByteArray(Charsets.UTF_8).size <= 255)
        assertTrue(emojiName.endsWith(".png"))
        for (i in emojiName.indices) {
            if (Character.isHighSurrogate(emojiName[i])) {
                assertTrue(i + 1 < emojiName.length && Character.isLowSurrogate(emojiName[i + 1]))
            }
            if (Character.isLowSurrogate(emojiName[i])) {
                assertTrue(i > 0 && Character.isHighSurrogate(emojiName[i - 1]))
            }
        }
    }

    @Test
    fun uniqueNumbersRepeats() {
        val taken = mutableSetOf<String>()
        assertEquals("a.txt", IncomingFiles.unique("a.txt", taken))
        assertEquals("a (2).txt", IncomingFiles.unique("a.txt", taken))
        assertEquals("a (3).txt", IncomingFiles.unique("a.txt", taken))
        assertEquals("Makefile", IncomingFiles.unique("Makefile", taken))
        assertEquals("Makefile (2)", IncomingFiles.unique("Makefile", taken))
    }

    @Test
    fun uniqueStaysUnderTheLimitWithLongExtensionsAndLargeCounters() {
        val full = "a".repeat(251) + ".txt"
        val taken = mutableSetOf<String>()
        assertEquals(full, IncomingFiles.unique(full, taken))
        val second = IncomingFiles.unique(full, taken)
        assertTrue(second.endsWith(" (2).txt"))
        assertTrue(second.toByteArray(Charsets.UTF_8).size <= 255)
        val third = IncomingFiles.unique(full, taken)
        assertTrue(third.endsWith(" (3).txt"))

        val longExt = "x." + "e".repeat(250)
        val firstLong = IncomingFiles.unique(longExt, taken)
        assertTrue(firstLong.toByteArray(Charsets.UTF_8).size <= 255)
        val secondLong = IncomingFiles.unique(longExt, taken)
        assertTrue(secondLong.toByteArray(Charsets.UTF_8).size <= 255)
        assertTrue(secondLong.endsWith(" (2)"))

        val huge = IncomingFiles.numberedName(full, 1_000_000)
        assertTrue(huge.endsWith(" (1000000).txt"))
        assertTrue(huge.toByteArray(Charsets.UTF_8).size <= 255)
    }

    @Test
    fun sizeAndSpaceHelpersHandleNegativesAndOverflow() {
        assertNull(IncomingFiles.normalizeDeclaredSize(-1L))
        assertEquals(0L, IncomingFiles.normalizeDeclaredSize(0L))
        assertEquals(42L, IncomingFiles.normalizeDeclaredSize(42L))

        assertEquals(15L, IncomingFiles.sumKnownBytesSaturating(listOf(null, -10L, 5L, 10L)))
        assertEquals(
            Long.MAX_VALUE,
            IncomingFiles.sumKnownBytesSaturating(listOf(Long.MAX_VALUE - 1, 100L)),
        )

        assertTrue(IncomingFiles.hasEnoughSpace(10L, 100L, marginBytes = 64L))
        assertFalse(IncomingFiles.hasEnoughSpace(Long.MAX_VALUE, 100L, marginBytes = 64L))
        assertFalse(IncomingFiles.hasEnoughSpace(0L, 32L, marginBytes = 64L))
    }

    @Test
    fun authorityParsingAndPolicyHandleCrossProfileAndOwnProviders() {
        val work = IncomingFiles.parseAuthority("10@com.work.provider")!!
        assertEquals(10, work.userId)
        assertEquals("com.work.provider", work.authority)

        assertNull(IncomingFiles.parseAuthority(""))
        assertNull(IncomingFiles.parseAuthority("10@"))
        assertNull(IncomingFiles.parseAuthority("user@example.com"))
        assertNull(IncomingFiles.parseAuthority("10@20@example.com"))
        assertNull(IncomingFiles.parseAuthority("example.com:8080"))

        val own = setOf("tech.lolli.toolbox.linux", "custom.own.provider")
        // Unresolved work-profile external provider is allowed.
        assertTrue(
            IncomingFiles.isAuthorityAllowed(
                parsed = work,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = null,
                resolvedUid = null,
            ),
        )
        // Unresolved same-profile provider fails closed.
        assertFalse(
            IncomingFiles.isAuthorityAllowed(
                parsed = IncomingFiles.parseAuthority("com.unknown.provider")!!,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = null,
                resolvedUid = null,
            ),
        )
        // Own provider via another profile prefix is still refused.
        assertFalse(
            IncomingFiles.isAuthorityAllowed(
                parsed = IncomingFiles.parseAuthority("10@tech.lolli.toolbox.linux")!!,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = null,
                resolvedUid = null,
            ),
        )
        assertFalse(
            IncomingFiles.isAuthorityAllowed(
                parsed = IncomingFiles.parseAuthority("10@custom.own.provider")!!,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = null,
                resolvedUid = null,
            ),
        )
        // Resolved provider matching own UID is refused even under a different package name.
        assertFalse(
            IncomingFiles.isAuthorityAllowed(
                parsed = IncomingFiles.parseAuthority("com.shared.uid.provider")!!,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = "com.other",
                resolvedUid = 10123,
            ),
        )
        // Resolved external provider is allowed.
        assertTrue(
            IncomingFiles.isAuthorityAllowed(
                parsed = IncomingFiles.parseAuthority("com.android.providers.downloads.documents")!!,
                myPackage = "tech.lolli.toolbox",
                myUserId = 0,
                myUid = 10123,
                ownAuthorities = own,
                resolvedPackage = "com.android.providers.downloads",
                resolvedUid = 10050,
            ),
        )
    }

    @Test
    fun copyBoundedEnforcesLimitsSpaceCancellationAndZeroReadTimeout() {
        val out = ByteArrayOutputStream()
        val total = LongArray(1)
        IncomingFiles.copyBounded(
            src = ByteArrayInputStream(byteArrayOf(1, 2, 3, 4)),
            dst = out,
            usableSpace = { 100L },
            totalCopied = total,
            marginBytes = 10L,
            spaceCheckInterval = 2L,
            maxFileBytes = 10L,
            maxBatchBytes = 10L,
        )
        assertEquals(4L, total[0])

        try {
            IncomingFiles.copyBounded(
                src = ByteArrayInputStream(ByteArray(12)),
                dst = ByteArrayOutputStream(),
                usableSpace = { 100L },
                totalCopied = LongArray(1),
                maxFileBytes = 10L,
                maxBatchBytes = 20L,
            )
            fail("Expected file limit IOException")
        } catch (_: IOException) {
        }

        try {
            IncomingFiles.copyBounded(
                src = ByteArrayInputStream(ByteArray(8)),
                dst = ByteArrayOutputStream(),
                usableSpace = { 100L },
                totalCopied = longArrayOf(6L),
                maxFileBytes = 20L,
                maxBatchBytes = 10L,
            )
            fail("Expected batch limit IOException")
        } catch (_: IOException) {
        }

        try {
            IncomingFiles.copyBounded(
                src = ByteArrayInputStream(ByteArray(8)),
                dst = ByteArrayOutputStream(),
                usableSpace = { 5L },
                totalCopied = LongArray(1),
                marginBytes = 10L,
                spaceCheckInterval = 4L,
            )
            fail("Expected out of space IOException")
        } catch (_: IOException) {
        }

        // Stop polling once declaredLength is reached so the next read observes EOF immediately.
        var pollCalls = 0
        val declaredOut = ByteArrayOutputStream()
        var firstRead = true
        val exactStream = object : InputStream() {
            override fun read(): Int = -1
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                return if (firstRead) {
                    firstRead = false
                    b[off] = 1
                    b[off + 1] = 2
                    2
                } else {
                    -1
                }
            }
        }
        IncomingFiles.copyBounded(
            src = exactStream,
            dst = declaredOut,
            usableSpace = { 100L },
            totalCopied = LongArray(1),
            awaitInput = {
                pollCalls++
                true
            },
            declaredLength = 2L,
        )
        assertEquals(1, pollCalls)
        assertEquals(2, declaredOut.size())

        var cancelled = false
        try {
            IncomingFiles.copyBounded(
                src = ByteArrayInputStream(ByteArray(4)),
                dst = ByteArrayOutputStream(),
                usableSpace = { 100L },
                totalCopied = LongArray(1),
                isCancelled = { true },
                onCancel = { cancelled = true },
            )
            fail("Expected cancellation IOException")
        } catch (_: IOException) {
            assertTrue(cancelled)
        }

        var fakeNow = 0L
        var parked = 0
        var zeroCancelled = false
        val zeroStream = object : InputStream() {
            override fun read(): Int = 0
            override fun read(b: ByteArray, off: Int, len: Int): Int = 0
        }
        try {
            IncomingFiles.copyBounded(
                src = zeroStream,
                dst = ByteArrayOutputStream(),
                usableSpace = { 100L },
                totalCopied = LongArray(1),
                idleTimeoutMs = 10L,
                deadlineNanos = TimeUnit.SECONDS.toNanos(10),
                onCancel = { zeroCancelled = true },
                nowNanos = { fakeNow },
                parkNanos = {
                    parked++
                    fakeNow += TimeUnit.MILLISECONDS.toNanos(6)
                },
            )
            fail("Expected zero-read idle timeout")
        } catch (_: IOException) {
            assertTrue(zeroCancelled)
            assertTrue(parked >= 2)
        }
    }

    @Test
    fun isStaleIgnoresZeroLastModified() {
        assertFalse(IncomingFiles.isStale(0L, 1_000L))
        assertFalse(IncomingFiles.isStale(-1L, 1_000L))
        assertTrue(IncomingFiles.isStale(999L, 1_000L))
        assertFalse(IncomingFiles.isStale(1_000L, 1_000L))
    }

    @Test
    fun deleteTreeRemovesRootSymlinkWithoutTouchingTarget() {
        val temp = Files.createTempDirectory("incoming-del")
        val targetDir = temp.resolve("target")
        Files.createDirectories(targetDir)
        val victim = targetDir.resolve("keep.txt")
        Files.write(victim, byteArrayOf(1, 2, 3))
        val link = temp.resolve("batch-link")
        Files.createSymbolicLink(link, targetDir)

        try {
            IncomingFiles.deleteTree(link.toFile()) { path ->
                Files.isSymbolicLink(java.nio.file.Paths.get(path))
            }
            assertFalse(Files.exists(link, java.nio.file.LinkOption.NOFOLLOW_LINKS))
            assertTrue(Files.exists(victim))
        } finally {
            Files.deleteIfExists(link)
            Files.deleteIfExists(victim)
            Files.deleteIfExists(targetDir)
            Files.deleteIfExists(temp)
        }
    }

    @Test
    fun boundedInboxQueueStagesCommitsAndRollsBackWithoutLosingOldest() {
        val queue = BoundedInboxQueue(maxPending = 2, maxStaged = 1)
        val id1 = queue.stage("first")!!
        assertTrue(queue.commit().isEmpty())
        val id2 = queue.stage("second")!!
        assertTrue(queue.commit().isEmpty())

        // Rollback on a full queue removes only the staged item and keeps existing ones.
        val failedId = queue.stage("failed-launch")!!
        assertEquals("failed-launch", queue.remove(failedId))
        assertTrue(queue.hasPending())

        // Staging past maxPending + maxStaged refuses cleanly without eviction.
        val id3 = queue.stage("third")!!
        assertNull(queue.stage("over-staged-limit"))
        assertEquals(listOf("first"), queue.commit())
        assertNull(queue.remove(id1))
        assertEquals("second", queue.take())
        assertEquals("third", queue.take())
        assertNull(queue.remove(id2))
        assertNull(queue.remove(id3))
        assertFalse(queue.hasPending())
    }

    @Test
    fun copyHandleCancelsStreamOnTimeout() {
        val handle = IncomingFiles.CopyHandle { false }
        var closed = false
        handle.attachStream(java.io.Closeable { closed = true })
        assertFalse(handle.isCancelled())
        handle.cancel(isTimeout = true)
        assertTrue(handle.timedOut)
        assertTrue(handle.isCancelled())
        assertTrue(closed)

        var lateClosed = false
        handle.attachStream(java.io.Closeable { lateClosed = true })
        assertTrue(lateClosed)
    }

    @Test
    fun runWithWatchdogRunsFinallyOnceOnRejectTimeoutAndSuccess() {
        val rejected = java.util.concurrent.ThreadPoolExecutor(
            1,
            1,
            1L,
            TimeUnit.SECONDS,
            java.util.concurrent.LinkedBlockingQueue(1),
        )
        rejected.shutdown()
        var rejectFinally = 0
        var rejectComplete = 0
        try {
            IncomingFiles.runWithWatchdog(
                executor = rejected,
                maxDurationMs = 500L,
                handle = IncomingFiles.CopyHandle { false },
                work = { "never" },
                onFinally = { rejectFinally++ },
                onComplete = { rejectComplete++ },
            )
            fail("Expected RejectedExecutionException")
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            assertEquals(1, rejectFinally)
            assertEquals(0, rejectComplete)
        }

        val busy = java.util.concurrent.ThreadPoolExecutor(
            1,
            1,
            1L,
            TimeUnit.SECONDS,
            java.util.concurrent.LinkedBlockingQueue(2),
        )
        try {
            val gate = java.util.concurrent.CountDownLatch(1)
            busy.execute { gate.await(2, TimeUnit.SECONDS) }

            val done = java.util.concurrent.CountDownLatch(1)
            val finallyCount = java.util.concurrent.atomic.AtomicInteger(0)
            var result: Result<String>? = null
            IncomingFiles.runWithWatchdog(
                executor = busy,
                maxDurationMs = 50L,
                handle = IncomingFiles.CopyHandle { false },
                work = { "late" },
                onFinally = { finallyCount.incrementAndGet() },
                onComplete = {
                    result = it
                    done.countDown()
                },
            )
            assertTrue(done.await(2, TimeUnit.SECONDS))
            assertTrue(result!!.isFailure)
            assertEquals(1, finallyCount.get())
            assertEquals(0, busy.queue.size)
            gate.countDown()

            val okDone = java.util.concurrent.CountDownLatch(1)
            val okFinally = java.util.concurrent.atomic.AtomicInteger(0)
            var okResult: Result<String>? = null
            IncomingFiles.runWithWatchdog(
                executor = busy,
                maxDurationMs = 500L,
                handle = IncomingFiles.CopyHandle { false },
                work = { "ok" },
                onFinally = { okFinally.incrementAndGet() },
                onComplete = {
                    okResult = it
                    okDone.countDown()
                },
            )
            assertTrue(okDone.await(2, TimeUnit.SECONDS))
            assertEquals("ok", okResult!!.getOrNull())
            assertEquals(1, okFinally.get())
        } finally {
            busy.shutdownNow()
        }
    }

    @Test
    fun dragExitTrackerSuppressesPrematureAndStaleExits() {
        val tracker = DragExitTracker()
        // Cancelled drag without drop sends exited.
        tracker.onDragStarted()
        assertTrue(tracker.onDragEnded(eventResult = false))

        // Accepted drop with event.result == true keeps hover state alive until performOperation.
        tracker.onDragStarted()
        val dropGen1 = tracker.onDropAccepted()
        assertFalse(tracker.onDragEnded(eventResult = true))
        assertTrue(tracker.isCurrent(dropGen1))

        // Starting a newer drag invalidates late delivery and exits from the previous drop.
        tracker.onDragStarted()
        assertFalse(tracker.isCurrent(dropGen1))
        tracker.onDropAccepted()
        assertTrue(tracker.onDragEnded(eventResult = false))
    }

    @Test
    fun intentPolicyPreventsMisroutingAndUngrantedSmuggling() {
        // ACTION_PROCESS_TEXT ignores clipData URIs.
        assertEquals(
            IncomingIntentPolicy.Result.Empty,
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_PROCESS_TEXT,
                hasReadGrantFlag = true,
                extraProcessText = null,
                extraText = null,
                extraStreams = emptyList(),
                clipUris = listOf("content://other/secret"),
            ),
        )
        assertEquals(
            IncomingIntentPolicy.Result.Text("echo hi"),
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_PROCESS_TEXT,
                hasReadGrantFlag = true,
                extraProcessText = "echo hi",
                extraText = null,
                extraStreams = emptyList(),
                clipUris = listOf("content://other/secret"),
            ),
        )

        // ACTION_SEND with EXTRA_TEXT and ungranted clipData prefers text.
        assertEquals(
            IncomingIntentPolicy.Result.Text("hello"),
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND,
                hasReadGrantFlag = false,
                extraProcessText = null,
                extraText = "hello",
                extraStreams = emptyList(),
                clipUris = listOf("content://other/thumb"),
            ),
        )

        // ACTION_SEND with EXTRA_TEXT and granted clipData preserves the attached file.
        assertEquals(
            IncomingIntentPolicy.Result.Files(listOf("content://other/photo")),
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND,
                hasReadGrantFlag = true,
                extraProcessText = null,
                extraText = "caption",
                extraStreams = emptyList(),
                clipUris = listOf("content://other/photo"),
            ),
        )

        // Missing read-grant flag reports PermissionMissing so UI can notify the user.
        assertEquals(
            IncomingIntentPolicy.Result.PermissionMissing,
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND,
                hasReadGrantFlag = false,
                extraProcessText = null,
                extraText = null,
                extraStreams = listOf("content://other/file"),
                clipUris = listOf("content://other/file"),
            ),
        )

        // EXTRA_STREAM entries absent from clipData are dropped (prevents grant smuggling).
        assertEquals(
            IncomingIntentPolicy.Result.Files(listOf("content://other/ok")),
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND_MULTIPLE,
                hasReadGrantFlag = true,
                extraProcessText = null,
                extraText = null,
                extraStreams = listOf(
                    "content://other/ok",
                    "content://victim/persisted",
                    "content://other/ok",
                ),
                clipUris = listOf("content://other/ok"),
            ),
        )

        // Count cap rejects oversized batches instead of silently dropping files.
        val many = (0..IncomingFiles.MAX_URIS).map { "content://other/$it" }
        assertTrue(
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND_MULTIPLE,
                hasReadGrantFlag = true,
                extraProcessText = null,
                extraText = null,
                extraStreams = many,
                clipUris = many,
            ) is IncomingIntentPolicy.Result.TooMany,
        )

        // Incomplete ClipData scan fails closed instead of importing a partial allowlist.
        assertEquals(
            IncomingIntentPolicy.Result.TooMany(500),
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND_MULTIPLE,
                hasReadGrantFlag = true,
                extraProcessText = null,
                extraText = null,
                extraStreams = listOf("content://other/a"),
                clipUris = emptyList<String>(),
                clipOverflow = true,
                clipItemCount = 500,
            ),
        )
        assertEquals(
            IncomingIntentPolicy.Result.PermissionMissing,
            IncomingIntentPolicy.extract(
                action = Intent.ACTION_SEND_MULTIPLE,
                hasReadGrantFlag = false,
                extraProcessText = null,
                extraText = null,
                extraStreams = emptyList<String>(),
                clipUris = emptyList<String>(),
                clipOverflow = true,
                clipItemCount = 500,
            ),
        )
    }
}
