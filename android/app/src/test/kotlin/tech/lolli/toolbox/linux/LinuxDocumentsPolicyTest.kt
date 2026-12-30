package tech.lolli.toolbox.linux

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedReader
import java.io.File
import java.io.StringReader
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Paths

class LinuxDocumentsPolicyTest {
    @Test
    fun validatesSystemNames() {
        assertTrue(LinuxDocumentsPolicy.isValidSystemName("alpine"))
        assertTrue(LinuxDocumentsPolicy.isValidSystemName("ubuntu-24.04"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName(""))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName(".hidden"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName(LinuxDocumentsPolicy.FILES_ROOT_ID))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName(".."))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a/b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a\\b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a\u0000b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a:b"))
    }

    @Test
    fun checksFileAndDirectoryModes() {
        assertTrue(LinuxDocumentsPolicy.isRegularFileMode(0x81A4)) // S_IFREG | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x41ED)) // S_IFDIR | 0755
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x11A4)) // S_IFIFO | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0xC1A4)) // S_IFSOCK | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x21A4)) // S_IFCHR | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x61A4)) // S_IFBLK | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0xA1FF)) // S_IFLNK | 0777

        assertTrue(LinuxDocumentsPolicy.isDirectoryMode(0x41ED)) // S_IFDIR | 0755
        assertFalse(LinuxDocumentsPolicy.isDirectoryMode(0x81A4)) // S_IFREG | 0644
        assertFalse(LinuxDocumentsPolicy.isDirectoryMode(0xA1FF)) // S_IFLNK | 0777
    }

    @Test
    fun parsesFilesAndLinuxDocumentIds() {
        val known = setOf("alpine")

        val filesRoot = LinuxDocumentsPolicy.parseDocumentId(".files:/", known::contains)
        assertEquals(LinuxDocumentsPolicy.DocId(".files", "/"), filesRoot)
        assertTrue(filesRoot!!.isFiles)
        assertEquals(".files:/", filesRoot.encoded)

        val nested = LinuxDocumentsPolicy.parseDocumentId(".files:/sub/../notes/a.txt", known::contains)
        assertEquals(LinuxDocumentsPolicy.DocId(".files", "/notes/a.txt"), nested)
        assertEquals(LinuxDocumentsPolicy.DocId(".files", "/notes"), nested!!.parent())
        assertEquals(LinuxDocumentsPolicy.DocId(".files", "/notes/a.txt/x"), nested.child("x"))

        assertEquals(
            LinuxDocumentsPolicy.DocId(".files", "/"),
            LinuxDocumentsPolicy.parseDocumentId(".files:", known::contains),
        )
        assertEquals(
            LinuxDocumentsPolicy.DocId(".files", "/a:b"),
            LinuxDocumentsPolicy.parseDocumentId(".files:/a:b", known::contains),
        )
        assertEquals(
            LinuxDocumentsPolicy.DocId(".files", "/etc/passwd"),
            LinuxDocumentsPolicy.parseDocumentId(".files:/../../etc/passwd", known::contains),
        )

        val linuxDoc = LinuxDocumentsPolicy.parseDocumentId("alpine:/etc/hosts", known::contains)
        assertEquals(LinuxDocumentsPolicy.DocId("alpine", "/etc/hosts"), linuxDoc)
        assertFalse(linuxDoc!!.isFiles)

        assertNull(LinuxDocumentsPolicy.parseDocumentId("", known::contains))
        assertNull(LinuxDocumentsPolicy.parseDocumentId(".files", known::contains))
        assertNull(LinuxDocumentsPolicy.parseDocumentId("no-colon", known::contains))
        assertNull(LinuxDocumentsPolicy.parseDocumentId(":/root", known::contains))
        assertNull(LinuxDocumentsPolicy.parseDocumentId("unknown:/etc", known::contains))
        assertNull(LinuxDocumentsPolicy.parseDocumentId(".files:/a\u0000b", known::contains))
    }

    @Test
    fun detectsCaseOnlySameInodeRenameWithoutMistakingHardLinks() {
        val same = LinuxDocumentsPolicy.FileIdentity(dev = 1L, ino = 42L)
        val other = LinuxDocumentsPolicy.FileIdentity(dev = 1L, ino = 99L)

        // Case-insensitive FS: `notes.txt` and `Notes.txt` resolve to the same inode and directory lists only `notes.txt`.
        assertTrue(
            LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = "notes.txt",
                newName = "Notes.txt",
                siblingNames = listOf("notes.txt", "other.txt"),
                oldId = same,
                targetId = same,
            ),
        )
        // Hard link on case-sensitive ext4: directory lists BOTH exact names even though inode matches.
        assertFalse(
            LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = "notes.txt",
                newName = "Notes.txt",
                siblingNames = listOf("notes.txt", "Notes.txt"),
                oldId = same,
                targetId = same,
            ),
        )
        // Distinct files with different inodes or different names.
        assertFalse(
            LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = "notes.txt",
                newName = "Notes.txt",
                siblingNames = listOf("notes.txt"),
                oldId = same,
                targetId = other,
            ),
        )
        assertFalse(
            LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = "notes.txt",
                newName = "notes.txt",
                siblingNames = listOf("notes.txt"),
                oldId = same,
                targetId = same,
            ),
        )
        assertFalse(
            LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = "notes.txt",
                newName = "other.txt",
                siblingNames = listOf("notes.txt"),
                oldId = same,
                targetId = same,
            ),
        )
    }

    @Test
    fun protectsInstalledMarkerOnlyForLinuxRoots() {
        val linuxDoc = LinuxDocumentsPolicy.DocId("alpine", "/.installed")
        val filesDoc = LinuxDocumentsPolicy.DocId(LinuxDocumentsPolicy.FILES_ROOT_ID, "/.installed")
        assertTrue(
            LinuxDocumentsPolicy.isProtectedMarker(
                linuxDoc,
                "/data/linux/alpine/.installed",
                "/data/linux/alpine",
                ".installed",
            ),
        )
        assertFalse(
            LinuxDocumentsPolicy.isProtectedMarker(
                linuxDoc,
                "/data/linux/alpine/sub/.installed",
                "/data/linux/alpine",
                ".installed",
            ),
        )
        assertFalse(
            LinuxDocumentsPolicy.isProtectedMarker(
                filesDoc,
                "/storage/emulated/0/Android/data/pkg/files/file/.installed",
                "/storage/emulated/0/Android/data/pkg/files/file",
                ".installed",
            ),
        )
    }

    @Test
    fun mapsLocalPathsToFilesDocumentIdsAndAncestors() {
        val roots = listOf(
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file",
            "/sdcard/Android/data/tech.lolli.toolbox/files/file",
        )

        assertEquals(
            listOf(".files:/"),
            LinuxDocumentsPolicy.filesDocumentIdsForPaths(
                listOf("/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file/"),
                roots,
            ),
        )

        assertEquals(
            listOf(".files:/srv1/logs/2026", ".files:/srv1/logs", ".files:/srv1", ".files:/"),
            LinuxDocumentsPolicy.filesDocumentIdsForPaths(
                listOf("/sdcard/Android/data/tech.lolli.toolbox/files/file/srv1/logs/2026/"),
                roots,
            ),
        )

        // Lexical + canonical pair matching the same path must deduplicate cleanly.
        assertEquals(
            listOf(".files:/docs", ".files:/"),
            LinuxDocumentsPolicy.filesDocumentIdsForPaths(
                listOf(
                    "/sdcard/Android/data/tech.lolli.toolbox/files/file/docs",
                    "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file/docs",
                ),
                roots,
            ),
        )

        // Sibling directories, parent Paths.doc, prefix collisions, relative paths, and NUL must be ignored.
        for (outside in listOf(
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files",
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/logs",
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file2/a",
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file/../logs",
            "relative/path",
            "",
            "/storage/emulated/0/Android/data/tech.lolli.toolbox/files/file/a\u0000b",
        )) {
            assertEquals(
                "Expected empty ids for $outside",
                emptyList<String>(),
                LinuxDocumentsPolicy.filesDocumentIdsForPaths(listOf(outside), roots),
            )
        }
        // Root path "/" must never be treated as a valid files root.
        assertEquals(
            emptyList<String>(),
            LinuxDocumentsPolicy.filesDocumentIdsForPaths(listOf("/etc/passwd"), listOf("/")),
        )
    }

    @Test
    fun readLabelBoundsInputSkipsLeadingBlanksAndPreservesSurrogates() {
        assertEquals(
            "Alpine Dev",
            LinuxDocumentsPolicy.readLabel(BufferedReader(StringReader("\n\n1\r\n2\r\n  Alpine Dev  \r\n4\r\n")), "alpine"),
        )
        assertEquals(
            "alpine",
            LinuxDocumentsPolicy.readLabel(BufferedReader(StringReader("1\n2\n   \n")), "alpine"),
        )
        assertEquals(
            "alpine",
            LinuxDocumentsPolicy.readLabel(BufferedReader(StringReader("1\n2")), "alpine"),
        )
        val hugeLine = "a".repeat(20_000)
        assertEquals(
            "alpine",
            LinuxDocumentsPolicy.readLabel(BufferedReader(StringReader("$hugeLine\n2\nlabel\n")), "alpine"),
        )
        val emojiLabel = "1\n2\n" + "a" + "😀".repeat(80) + "\n"
        val bounded = LinuxDocumentsPolicy.readLabel(BufferedReader(StringReader(emojiLabel)), "alpine")
        assertTrue(bounded.toByteArray(Charsets.UTF_8).size <= 256)
        for (i in bounded.indices) {
            if (Character.isHighSurrogate(bounded[i])) {
                assertTrue(i + 1 < bounded.length && Character.isLowSurrogate(bounded[i + 1]))
            }
            if (Character.isLowSurrogate(bounded[i])) {
                assertTrue(i > 0 && Character.isHighSurrogate(bounded[i - 1]))
            }
        }
    }

    @Test
    fun checkNameAndCandidatesRespectUtf8Limit() {
        assertEquals("ok.txt", LinuxDocumentsPolicy.checkName(" ok.txt "))
        for (bad in listOf("", "   ", ".", "..", "a/b", "a\u0000b", "文".repeat(100))) {
            assertTrue("Expected rejection for $bad", runCatching { LinuxDocumentsPolicy.checkName(bad) }.isFailure)
        }

        val maxBase = "a".repeat(251) + ".txt"
        assertEquals(maxBase, LinuxDocumentsPolicy.nextCandidateName(maxBase, 0))
        val first = LinuxDocumentsPolicy.nextCandidateName(maxBase, 1)
        assertTrue(first.endsWith(" (1).txt"))
        assertTrue(first.toByteArray(Charsets.UTF_8).size <= 255)
    }

    @Test
    fun deleteTreeIsIterativeAndNeverFollowsSymlinks() {
        val temp = Files.createTempDirectory("linux-doc-del")
        val outside = Files.createTempDirectory("linux-doc-outside")
        val victim = outside.resolve("keep.txt")
        Files.write(victim, byteArrayOf(42))

        val nestedRoot = temp.resolve("tree")
        var current = nestedRoot
        repeat(60) { i ->
            current = current.resolve("d$i")
        }
        Files.createDirectories(current)
        Files.write(current.resolve("leaf.txt"), byteArrayOf(1))
        Files.createSymbolicLink(nestedRoot.resolve("escape"), outside)

        try {
            LinuxDocumentsPolicy.deleteTree(
                nestedRoot.toFile(),
                isLink = { Files.isSymbolicLink(Paths.get(it)) },
                exists = { Files.exists(Paths.get(it), LinkOption.NOFOLLOW_LINKS) },
            )
            assertFalse(Files.exists(nestedRoot, LinkOption.NOFOLLOW_LINKS))
            assertTrue(Files.exists(victim))
        } finally {
            Files.deleteIfExists(victim)
            Files.deleteIfExists(outside)
            Files.deleteIfExists(temp)
        }
    }

    @Test
    fun renameViaStagingNeverReplacesConcurrentWriterAndReportsStrandedOnConflict() {
        val dir = File("/tmp/sb-rename-test")
        val source = File(dir, "notes.txt")
        val target = File(dir, "Notes.txt")

        // Happy path: retries colliding staging candidate atomically (no pre-check TOCTOU).
        val ops = mutableListOf<Pair<String, String>>()
        val names = ArrayDeque(listOf(".sb-rename-busy", ".sb-rename-free", ".sb-rename-unused"))
        var stranded: File? = null
        LinuxDocumentsPolicy.renameViaStaging(
            source = source,
            target = target,
            parentDir = dir,
            renameNoReplace = { from, to ->
                ops.add(from.name to to.name)
                if (to.name == ".sb-rename-busy") {
                    LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
                } else {
                    LinuxDocumentsPolicy.RenameResult.OK
                }
            },
            nextStagingName = { names.removeFirst() },
            onStranded = { stranded = it },
        )
        assertEquals(
            listOf(
                "notes.txt" to ".sb-rename-busy",
                "notes.txt" to ".sb-rename-free",
                ".sb-rename-free" to "Notes.txt",
            ),
            ops,
        )
        assertNull(stranded)

        // Concurrent write lands in the staging window on a case-insensitive FS:
        // both commit (to Notes.txt) and rollback (to notes.txt) see ALREADY_EXISTS
        // and refuse to replace it, leaving the original file preserved at staging.
        val raceOps = mutableListOf<Pair<String, String>>()
        var raceStranded: File? = null
        val raceErr = runCatching {
            LinuxDocumentsPolicy.renameViaStaging(
                source = source,
                target = target,
                parentDir = dir,
                renameNoReplace = { from, to ->
                    raceOps.add(from.name to to.name)
                    if (from.name == "notes.txt") {
                        LinuxDocumentsPolicy.RenameResult.OK
                    } else {
                        LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
                    }
                },
                nextStagingName = { ".sb-rename-preserved" },
                onStranded = { raceStranded = it },
            )
        }.exceptionOrNull()
        assertTrue(raceErr is IllegalStateException)
        assertEquals(
            listOf(
                "notes.txt" to ".sb-rename-preserved",
                ".sb-rename-preserved" to "Notes.txt",
                ".sb-rename-preserved" to "notes.txt",
            ),
            raceOps,
        )
        assertEquals(".sb-rename-preserved", raceStranded?.name)
        assertTrue(raceErr!!.message!!.contains(".sb-rename-preserved"))

        // Commit fails with non-conflict error while source is still free: rollback restores cleanly.
        val rollbackOps = mutableListOf<Pair<String, String>>()
        var rollbackStranded: File? = null
        val rollbackErr = runCatching {
            LinuxDocumentsPolicy.renameViaStaging(
                source = source,
                target = target,
                parentDir = dir,
                renameNoReplace = { from, to ->
                    rollbackOps.add(from.name to to.name)
                    if (to.name == "Notes.txt") {
                        LinuxDocumentsPolicy.RenameResult.FAILED
                    } else {
                        LinuxDocumentsPolicy.RenameResult.OK
                    }
                },
                nextStagingName = { ".sb-rename-stage" },
                onStranded = { rollbackStranded = it },
            )
        }.exceptionOrNull()
        assertTrue(rollbackErr is IllegalStateException)
        assertEquals(
            listOf(
                "notes.txt" to ".sb-rename-stage",
                ".sb-rename-stage" to "Notes.txt",
                ".sb-rename-stage" to "notes.txt",
            ),
            rollbackOps,
        )
        assertNull(rollbackStranded)
        assertFalse(rollbackErr!!.message!!.contains("rollback failed"))

        // Commit hits ALREADY_EXISTS while source becomes free before rollback:
        // rollback restores cleanly and reports destination conflict without stranding.
        var conflictRollbackStranded: File? = null
        val conflictRollbackErr = runCatching {
            LinuxDocumentsPolicy.renameViaStaging(
                source = source,
                target = target,
                parentDir = dir,
                renameNoReplace = { _, to ->
                    if (to.name == "Notes.txt") {
                        LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
                    } else {
                        LinuxDocumentsPolicy.RenameResult.OK
                    }
                },
                nextStagingName = { ".sb-rename-stage" },
                onStranded = { conflictRollbackStranded = it },
            )
        }.exceptionOrNull()
        assertTrue(conflictRollbackErr is IllegalStateException)
        assertEquals("Notes.txt already exists", conflictRollbackErr!!.message)
        assertNull(conflictRollbackStranded)

        // Staging candidates exhausted: throws allocation failure without stranding.
        var attempts = 0
        var exhaustedStranded: File? = null
        val exhaustedErr = runCatching {
            LinuxDocumentsPolicy.renameViaStaging(
                source = source,
                target = target,
                parentDir = dir,
                renameNoReplace = { _, _ ->
                    attempts++
                    LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
                },
                nextStagingName = { ".sb-rename-taken-$attempts" },
                onStranded = { exhaustedStranded = it },
            )
        }.exceptionOrNull()
        assertTrue(exhaustedErr is IllegalStateException)
        assertEquals(64, attempts)
        assertEquals("Could not allocate temporary rename target", exhaustedErr!!.message)
        assertNull(exhaustedStranded)

        // Staging move fails outright: aborts immediately (1 attempt) without stranding.
        var stageFailAttempts = 0
        var stageFailStranded: File? = null
        val stageFailErr = runCatching {
            LinuxDocumentsPolicy.renameViaStaging(
                source = source,
                target = target,
                parentDir = dir,
                renameNoReplace = { _, _ ->
                    stageFailAttempts++
                    LinuxDocumentsPolicy.RenameResult.FAILED
                },
                nextStagingName = { ".sb-rename-stage" },
                onStranded = { stageFailStranded = it },
            )
        }.exceptionOrNull()
        assertTrue(stageFailErr is IllegalStateException)
        assertEquals(1, stageFailAttempts)
        assertNull(stageFailStranded)
    }
}
