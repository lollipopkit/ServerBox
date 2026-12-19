package tech.lolli.toolbox.linux

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedReader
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
        assertFalse(LinuxDocumentsPolicy.isValidSystemName(".."))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a/b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a\\b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a\u0000b"))
        assertFalse(LinuxDocumentsPolicy.isValidSystemName("a:b"))
    }

    @Test
    fun checksRegularFileMode() {
        assertTrue(LinuxDocumentsPolicy.isRegularFileMode(0x81A4)) // S_IFREG | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x41ED)) // S_IFDIR | 0755
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x11A4)) // S_IFIFO | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0xC1A4)) // S_IFSOCK | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x21A4)) // S_IFCHR | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0x61A4)) // S_IFBLK | 0644
        assertFalse(LinuxDocumentsPolicy.isRegularFileMode(0xA1FF)) // S_IFLNK | 0777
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
}
