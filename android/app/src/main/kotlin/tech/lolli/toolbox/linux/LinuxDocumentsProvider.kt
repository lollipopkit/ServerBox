package tech.lolli.toolbox.linux

import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.webkit.MimeTypeMap
import tech.lolli.toolbox.R
import tech.lolli.toolbox.incoming.IncomingFiles
import java.io.BufferedReader
import java.io.File
import java.io.FileDescriptor
import java.io.FileNotFoundException

/** Pure policy helpers for [LinuxDocumentsProvider], extracted for JVM unit tests. */
internal object LinuxDocumentsPolicy {
    private const val MAX_LABEL_BYTES = 256
    private const val MAX_MARKER_CHARS = 4096
    private const val S_IFMT = 0xF000
    private const val S_IFREG = 0x8000

    fun isValidSystemName(name: String): Boolean =
        name.isNotEmpty() &&
            !name.startsWith('.') &&
            !name.contains('/') &&
            !name.contains('\\') &&
            !name.contains('\u0000') &&
            !name.contains(':')

    fun isRegularFileMode(mode: Int): Boolean = (mode and S_IFMT) == S_IFREG

    fun checkName(name: String): String {
        val trimmed = name.trim()
        if (trimmed.isEmpty() ||
            trimmed == "." ||
            trimmed == ".." ||
            trimmed.contains('/') ||
            trimmed.contains('\u0000') ||
            trimmed.toByteArray(Charsets.UTF_8).size > IncomingFiles.MAX_NAME_BYTES
        ) {
            throw IllegalArgumentException("Invalid name: $name")
        }
        return trimmed
    }

    /** Reads the marker's third line (ignoring leading blanks) with bounded input and UTF-8 truncation. */
    fun readLabel(reader: BufferedReader, fallback: String): String {
        val buf = CharArray(MAX_MARKER_CHARS)
        var readTotal = 0
        while (readTotal < MAX_MARKER_CHARS) {
            val n = reader.read(buf, readTotal, MAX_MARKER_CHARS - readTotal)
            if (n < 0) break
            readTotal += n
        }
        if (readTotal == 0) return fallback
        val lines = String(buf, 0, readTotal).trimStart().split('\n')
        val raw = lines.getOrNull(2)?.trim().orEmpty()
        if (raw.isEmpty()) return fallback
        return IncomingFiles.takeUtf8Prefix(raw, MAX_LABEL_BYTES).trimEnd().ifEmpty { fallback }
    }

    /** Iteratively removes [file] and directory descendants without following symlinks. */
    fun deleteTree(
        file: File,
        isLink: (String) -> Boolean,
        exists: (String) -> Boolean,
    ) {
        val stack = ArrayDeque<Pair<File, Boolean>>()
        stack.addLast(file to false)
        while (stack.isNotEmpty()) {
            val (node, expanded) = stack.removeLast()
            if (!expanded && !isLink(node.path) && node.isDirectory) {
                stack.addLast(node to true)
                val children = node.list() ?: continue
                for (name in children) {
                    stack.addLast(File(node, name) to false)
                }
            } else if (!node.delete() && exists(node.path)) {
                throw IllegalStateException("Could not delete ${node.name}")
            }
        }
    }

    fun nextCandidateName(base: String, attempt: Int): String =
        if (attempt == 0) base else IncomingFiles.numberedName(base, attempt, IncomingFiles.MAX_NAME_BYTES)
}

/**
 * Each installed Linux system as a root of the system file picker (#1583), so
 * files move between it and the rest of the phone without a network server.
 *
 * A system is a directory under `filesDir/linux` holding the marker the app
 * writes when it installs one — the layout `AndroidRootfs` scans. Its whole
 * tree is offered, `/` down, since that is where anything a user builds or
 * downloads inside it may be.
 *
 * A document id is `<system>:<guest path>`. Every access resolves that path
 * with [GuestPath], so links inside the rootfs point where they point for the
 * guest, and neither a link nor a crafted id reaches anything outside it.
 *
 * Resolved, then used as a path: a guest process swapping a checked directory
 * for a link in between is not guarded against, and does not need to be. The
 * guest runs as this app's uid under proot, which is no sandbox (it has the
 * host's `/proc`), so it can already reach everything this provider can.
 *
 * Only the system's picker can bind here: the manifest guards this provider
 * with `MANAGE_DOCUMENTS`, and another app gets a file only after the user
 * picks it there.
 */
class LinuxDocumentsProvider : DocumentsProvider() {
    companion object {
        /** `LinuxProfile.marker`. */
        private const val MARKER = ".installed"
        private const val MAX_CREATE_ATTEMPTS = 10_000
        private const val REGULAR_FILE_MODE = 0x1A4 // 0644

        private val ROOT_PROJECTION = arrayOf(
            Root.COLUMN_ROOT_ID,
            Root.COLUMN_FLAGS,
            Root.COLUMN_ICON,
            Root.COLUMN_TITLE,
            Root.COLUMN_SUMMARY,
            Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_AVAILABLE_BYTES,
        )

        private val DOCUMENT_PROJECTION = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_FLAGS,
            Document.COLUMN_SIZE,
        )

        private fun authority(context: Context) = "${context.packageName}.linux"

        /** Tells the picker the list of systems changed. */
        fun notifyRootsChanged(context: Context) {
            context.contentResolver.notifyChange(
                DocumentsContract.buildRootsUri(authority(context)),
                null,
            )
        }
    }

    private data class Doc(val system: String, val path: String) {
        val id get() = "$system:$path"
    }

    private val mutationLock = Any()
    private val container get() = File(context!!.filesDir, "linux")

    override fun onCreate() = true

    // --- Roots ---

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val cursor = MatrixCursor(projection ?: ROOT_PROJECTION)
        val ctx = context!!
        for (system in systems()) {
            val root = File(container, system)
            cursor.newRow().apply {
                add(Root.COLUMN_ROOT_ID, system)
                add(
                    Root.COLUMN_FLAGS,
                    Root.FLAG_SUPPORTS_CREATE or
                        Root.FLAG_SUPPORTS_IS_CHILD or
                        Root.FLAG_LOCAL_ONLY,
                )
                add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
                add(Root.COLUMN_TITLE, ctx.getString(R.string.app_name))
                add(Root.COLUMN_SUMMARY, label(system))
                add(Root.COLUMN_DOCUMENT_ID, Doc(system, "/").id)
                add(Root.COLUMN_AVAILABLE_BYTES, root.usableSpace)
            }
        }
        cursor.setNotificationUri(
            ctx.contentResolver,
            DocumentsContract.buildRootsUri(authority(ctx)),
        )
        return cursor
    }

    /** The installed systems: directories carrying a regular marker file. */
    private fun systems(): List<String> =
        container.listFiles()
            ?.filter { isSystem(it.name) }
            ?.map { it.name }
            ?.sorted()
            .orEmpty()

    private fun isSystem(name: String): Boolean {
        if (!LinuxDocumentsPolicy.isValidSystemName(name)) return false
        val dir = File(container, name)
        if (isLink(dir.path) || !dir.isDirectory) return false
        val marker = File(dir, MARKER)
        return isRegularFileNoFollow(marker.path)
    }

    /** The label the user gave it: the marker's third line. */
    private fun label(system: String): String =
        runCatching {
            val marker = File(File(container, system), MARKER)
            if (!isRegularFileNoFollow(marker.path)) return@runCatching system
            marker.bufferedReader(Charsets.UTF_8).use {
                LinuxDocumentsPolicy.readLabel(it, system)
            }
        }.getOrDefault(system)

    // --- Documents ---

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val doc = parse(documentId)
        val raw = resolve(doc, followLast = false)
        if (!exists(raw.path)) throw FileNotFoundException(documentId)
        val cursor = MatrixCursor(projection ?: DOCUMENT_PROJECTION)
        addRow(cursor, doc, raw)
        return cursor
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val parent = parse(parentDocumentId)
        val dir = resolve(parent, followLast = true)
        if (!dir.isDirectory) throw FileNotFoundException(parentDocumentId)
        val cursor = MatrixCursor(projection ?: DOCUMENT_PROJECTION)
        // The rootfs's own top, however it was reached: a link to `/` is one.
        val atTop = dir.path == File(container, parent.system).path
        for (name in dir.list().orEmpty().sorted()) {
            // The app's own bookkeeping, hidden from the guest's `ls` as well.
            if (atTop && name == MARKER) continue
            try {
                val child = Doc(parent.system, GuestPath.child(parent.path, name))
                val raw = resolve(child, followLast = false)
                if (!exists(raw.path)) continue
                addRow(cursor, child, raw)
            } catch (_: FileNotFoundException) {
                // Skip cyclic, unreadable, or marker-target entries instead of failing the directory.
            }
        }
        cursor.setNotificationUri(
            context!!.contentResolver,
            childrenUri(parent),
        )
        return cursor
    }

    override fun openDocument(
        documentId: String,
        mode: String,
        signal: CancellationSignal?,
    ): ParcelFileDescriptor {
        val doc = parse(documentId)
        val raw = resolve(doc, followLast = false)
        val file = resolve(doc, followLast = true)
        val pfdMode = ParcelFileDescriptor.parseMode(mode)
        val creates = (pfdMode and ParcelFileDescriptor.MODE_CREATE) != 0
        val truncates = (pfdMode and ParcelFileDescriptor.MODE_TRUNCATE) != 0
        val access = when (pfdMode and ParcelFileDescriptor.MODE_READ_WRITE) {
            ParcelFileDescriptor.MODE_WRITE_ONLY -> OsConstants.O_WRONLY
            ParcelFileDescriptor.MODE_READ_WRITE -> OsConstants.O_RDWR
            else -> OsConstants.O_RDONLY
        }
        val baseFlags = access or
            (if ((pfdMode and ParcelFileDescriptor.MODE_APPEND) != 0) OsConstants.O_APPEND else 0) or
            OsConstants.O_NONBLOCK or
            OsConstants.O_NOFOLLOW
        var didCreate = false
        val fd: FileDescriptor = try {
            if (creates) {
                // Serialize create-mode opens with renameDocument so rename cannot overwrite a newly created target.
                synchronized(mutationLock) {
                    if (isLink(raw.path) && !exists(file.path)) {
                        throw FileNotFoundException("$documentId is a dangling link")
                    }
                    try {
                        Os.open(file.path, baseFlags or OsConstants.O_CREAT or OsConstants.O_EXCL, REGULAR_FILE_MODE)
                            .also { didCreate = true }
                    } catch (e: ErrnoException) {
                        if (e.errno != OsConstants.EEXIST) throw e
                        Os.open(file.path, baseFlags, 0)
                    }
                }
            } else {
                Os.open(file.path, baseFlags, 0)
            }
        } catch (e: ErrnoException) {
            throw FileNotFoundException("Cannot open $documentId: ${e.message}")
        }
        return try {
            val stat = Os.fstat(fd)
            if (!LinuxDocumentsPolicy.isRegularFileMode(stat.st_mode)) {
                throw FileNotFoundException("$documentId is not a regular file")
            }
            if (truncates && !didCreate) {
                Os.ftruncate(fd, 0L)
            }
            val pfd = ParcelFileDescriptor.dup(fd)
            if (didCreate) {
                notifyChildren(Doc(doc.system, GuestPath.parent(doc.path)))
            }
            pfd
        } catch (e: ErrnoException) {
            throw FileNotFoundException("Cannot access $documentId: ${e.message}")
        } finally {
            try {
                Os.close(fd)
            } catch (_: ErrnoException) {
            }
        }
    }

    /**
     * What a tree grant is checked against, so it compares where the two
     * documents actually are: `/root/up/etc` is not under `/root` when `up`
     * links to `/`, whatever the id says. As `ExternalStorageProvider` does
     * with canonical paths — which also means a link inside a granted tree
     * that points out of it is outside it, for reading and for deleting.
     */
    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean =
        runCatching {
            val parent = parse(parentDocumentId)
            val doc = parse(documentId)
            parent.system == doc.system && GuestPath.isWithin(
                resolve(parent, followLast = true).path,
                resolve(doc, followLast = true).path,
            )
        }.getOrDefault(false)

    override fun createDocument(
        parentDocumentId: String,
        mimeType: String,
        displayName: String,
    ): String = synchronized(mutationLock) {
        val parent = parse(parentDocumentId)
        val dir = resolve(parent, followLast = true)
        if (!dir.isDirectory) throw FileNotFoundException(parentDocumentId)
        val base = LinuxDocumentsPolicy.checkName(displayName)
        val markerPath = File(container, "${parent.system}/$MARKER").path
        var attempt = 0
        while (attempt < MAX_CREATE_ATTEMPTS) {
            val name = LinuxDocumentsPolicy.nextCandidateName(base, attempt)
            val target = File(dir, name)
            if (target.path == markerPath || exists(target.path)) {
                attempt++
                continue
            }
            val created = if (mimeType == Document.MIME_TYPE_DIR) {
                target.mkdir()
            } else {
                target.createNewFile()
            }
            if (created) {
                notifyChildren(parent)
                return@synchronized Doc(parent.system, GuestPath.child(parent.path, name)).id
            }
            if (exists(target.path)) {
                attempt++
                continue
            }
            throw IllegalStateException("Could not create $name")
        }
        throw IllegalStateException("Could not allocate free name for $base")
    }

    override fun deleteDocument(documentId: String) = synchronized(mutationLock) {
        val doc = parse(documentId)
        if (doc.path == "/") throw UnsupportedOperationException("Cannot delete the root")
        val target = resolve(doc, followLast = false)
        if (!exists(target.path)) throw FileNotFoundException(documentId)
        LinuxDocumentsPolicy.deleteTree(target, ::isLink, ::exists)
        notifyChildren(Doc(doc.system, GuestPath.parent(doc.path)))
    }

    override fun renameDocument(documentId: String, displayName: String): String? = synchronized(mutationLock) {
        val doc = parse(documentId)
        if (doc.path == "/") throw UnsupportedOperationException("Cannot rename the root")
        val file = resolve(doc, followLast = false)
        if (!exists(file.path)) throw FileNotFoundException(documentId)
        val name = LinuxDocumentsPolicy.checkName(displayName)
        // Return null for a no-op so Android keeps existing URI grants for the unchanged ID.
        if (name == file.name) return@synchronized null
        val target = File(file.parentFile, name)
        val markerPath = File(container, "${doc.system}/$MARKER").path
        if (target.path == markerPath) throw IllegalArgumentException("Invalid name: $displayName")
        if (exists(target.path)) throw IllegalStateException("$name already exists")
        if (!file.renameTo(target)) throw IllegalStateException("Could not rename to $name")
        val parent = Doc(doc.system, GuestPath.parent(doc.path))
        notifyChildren(parent)
        return@synchronized Doc(doc.system, GuestPath.child(parent.path, name)).id
    }

    // --- Helpers ---

    private fun parse(documentId: String): Doc {
        val at = documentId.indexOf(':')
        if (at <= 0) throw FileNotFoundException(documentId)
        val system = documentId.substring(0, at)
        if (!isSystem(system)) throw FileNotFoundException(documentId)
        return Doc(system, GuestPath.normalize(documentId.substring(at + 1)))
    }

    private fun resolve(doc: Doc, followLast: Boolean): File {
        val root = File(container, doc.system).path
        val host = GuestPath.resolve(root, doc.path, followLast, ::readLink)
            ?: throw FileNotFoundException("Too many links: ${doc.id}")
        // The marker is the app's, however it is named — `/.installed`, or
        // through a link to `/` — and deleting it uninstalls the system.
        if (host == File(root, MARKER).path) throw FileNotFoundException(doc.id)
        return File(host)
    }

    private fun addRow(cursor: MatrixCursor, doc: Doc, rawFile: File) {
        // What a link points to is what the picker shows, so `/bin` opens as a
        // directory. A dangling link stays non-writable so the user can delete it
        // when browsing directly; tree grants still confine via `isChildDocument`.
        val file = resolve(doc, followLast = true)
        val targetStat = try {
            Os.lstat(file.path)
        } catch (_: ErrnoException) {
            null
        }
        val isDir = targetStat != null && OsConstants.S_ISDIR(targetStat.st_mode)
        val isReg = targetStat != null && LinuxDocumentsPolicy.isRegularFileMode(targetStat.st_mode)
        val dirWritable = isDir && file.canWrite()
        val parentWritable = rawFile.parentFile?.canWrite() == true
        var flags = 0
        if (isDir) {
            if (dirWritable) flags = flags or Document.FLAG_DIR_SUPPORTS_CREATE
        } else if (isReg && file.canWrite()) {
            flags = flags or Document.FLAG_SUPPORTS_WRITE
        }
        if (doc.path != "/" && parentWritable) {
            flags = flags or Document.FLAG_SUPPORTS_DELETE or
                Document.FLAG_SUPPORTS_RENAME
        }
        cursor.newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, doc.id)
            add(Document.COLUMN_DISPLAY_NAME, if (doc.path == "/") label(doc.system) else GuestPath.name(doc.path))
            add(Document.COLUMN_MIME_TYPE, if (isDir) Document.MIME_TYPE_DIR else mimeOf(doc.path))
            add(Document.COLUMN_LAST_MODIFIED, if (targetStat != null) file.lastModified() else rawFile.lastModified())
            add(Document.COLUMN_FLAGS, flags)
            add(Document.COLUMN_SIZE, if (isDir) null else targetStat?.st_size ?: 0L)
        }
    }

    private fun mimeOf(path: String): String {
        val ext = GuestPath.name(path).substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: "application/octet-stream"
    }

    private fun childrenUri(parent: Doc) =
        DocumentsContract.buildChildDocumentsUri(authority(context!!), parent.id)

    private fun notifyChildren(parent: Doc) {
        context!!.contentResolver.notifyChange(childrenUri(parent), null)
    }

    /**
     * [path]'s target, or null when it is not a link. A link that cannot be
     * read fails the lookup: passing it on as a plain path would let the
     * kernel resolve it against the phone's `/`.
     */
    private fun readLink(path: String): String? {
        if (!isLink(path)) return null
        return try {
            Os.readlink(path)
        } catch (e: ErrnoException) {
            throw FileNotFoundException("Unreadable link: ${e.message}")
        }
    }

    private fun isRegularFileNoFollow(path: String): Boolean =
        try {
            LinuxDocumentsPolicy.isRegularFileMode(Os.lstat(path).st_mode)
        } catch (_: ErrnoException) {
            false
        }

    private fun isLink(path: String): Boolean =
        try {
            OsConstants.S_ISLNK(Os.lstat(path).st_mode)
        } catch (_: ErrnoException) {
            false
        }

    /** Whether anything is at [path], a dangling link included. */
    private fun exists(path: String): Boolean =
        try {
            Os.lstat(path)
            true
        } catch (_: ErrnoException) {
            false
        }
}
