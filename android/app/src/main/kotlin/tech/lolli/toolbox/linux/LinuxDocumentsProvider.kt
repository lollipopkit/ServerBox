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
import android.util.Log
import android.webkit.MimeTypeMap
import tech.lolli.toolbox.R
import tech.lolli.toolbox.incoming.IncomingFiles
import java.io.BufferedReader
import java.io.File
import java.io.FileDescriptor
import java.io.FileNotFoundException
import java.util.UUID

/** Pure policy helpers for [LinuxDocumentsProvider], extracted for JVM unit tests. */
internal object LinuxDocumentsPolicy {
    /**
     * Reserved root ID for the app's local user files directory (`Paths.file`).
     * Starts with `.` so it can never collide with an installed Linux system
     * name (rejected by [isValidSystemName]).
     */
    const val FILES_ROOT_ID = ".files"

    private const val MAX_LABEL_BYTES = 256
    private const val MAX_MARKER_CHARS = 4096
    private const val MAX_STAGING_ATTEMPTS = 64
    private const val S_IFMT = 0xF000
    private const val S_IFDIR = 0x4000
    private const val S_IFREG = 0x8000

    data class FileIdentity(val dev: Long, val ino: Long)

    data class DocId(val rootId: String, val path: String) {
        val isFiles: Boolean get() = isFilesRoot(rootId)
        val encoded: String get() = "$rootId:$path"

        fun parent(): DocId = DocId(rootId, GuestPath.parent(path))
        fun child(name: String): DocId = DocId(rootId, GuestPath.child(path, name))
    }

    fun isFilesRoot(rootId: String): Boolean = rootId == FILES_ROOT_ID

    fun isValidSystemName(name: String): Boolean =
        name.isNotEmpty() &&
            !name.startsWith('.') &&
            !name.contains('/') &&
            !name.contains('\\') &&
            !name.contains('\u0000') &&
            !name.contains(':')

    fun isDirectoryMode(mode: Int): Boolean = (mode and S_IFMT) == S_IFDIR

    fun isRegularFileMode(mode: Int): Boolean = (mode and S_IFMT) == S_IFREG

    fun parseDocumentId(documentId: String, isKnownSystem: (String) -> Boolean): DocId? {
        val at = documentId.indexOf(':')
        if (at <= 0) return null
        val rootId = documentId.substring(0, at)
        if (!isFilesRoot(rootId) && !isKnownSystem(rootId)) return null
        val rawPath = documentId.substring(at + 1)
        if (rawPath.contains('\u0000')) return null
        return DocId(rootId, GuestPath.normalize(rawPath))
    }

    fun isProtectedMarker(doc: DocId, hostPath: String, rootPath: String, markerName: String): Boolean =
        !doc.isFiles && hostPath == File(rootPath, markerName).path

    /**
     * Whether renaming [oldName] to [newName] is a case-only rename of the same
     * inode on a case-insensitive filesystem (such as Android external storage
     * FUSE/sdcardfs), rather than a collision with a distinct entry or hard link.
     */
    fun isCaseOnlySameFileRename(
        oldName: String,
        newName: String,
        siblingNames: Iterable<String>,
        oldId: FileIdentity?,
        targetId: FileIdentity?,
    ): Boolean =
        oldName != newName &&
            oldName.equals(newName, ignoreCase = true) &&
            oldId != null &&
            oldId == targetId &&
            siblingNames.none { it == newName }

    /**
     * Maps local host directory paths under [rootPaths] (`Paths.file`, both
     * lexical and symlink-resolved forms) to `.files:/...` document IDs from
     * deepest directory up to `.files:/` so SAF clients refresh every affected
     * ancestor directory.
     */
    fun filesDocumentIdsForPaths(
        targetPaths: Iterable<String>,
        rootPaths: Iterable<String>,
    ): List<String> {
        val normalizedRoots = rootPaths.mapNotNull(::normalizeHostPath).filter { it != "/" }.distinct()
        val normalizedTargets = targetPaths.mapNotNull(::normalizeHostPath).distinct()
        if (normalizedRoots.isEmpty() || normalizedTargets.isEmpty()) return emptyList()

        val out = LinkedHashSet<String>()
        for (base in normalizedRoots) {
            for (target in normalizedTargets) {
                if (target == base) {
                    out.add(DocId(FILES_ROOT_ID, "/").encoded)
                    continue
                }
                if (!target.startsWith("$base/")) continue
                val parts = target.substring(base.length + 1).split('/').filter { it.isNotEmpty() }
                for (count in parts.size downTo 1) {
                    out.add(DocId(FILES_ROOT_ID, "/" + parts.take(count).joinToString("/")).encoded)
                }
                out.add(DocId(FILES_ROOT_ID, "/").encoded)
            }
        }
        return out.toList()
    }

    private fun normalizeHostPath(path: String): String? {
        if (!path.startsWith("/") || path.contains('\u0000')) return null
        return GuestPath.normalize(path)
    }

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

    enum class RenameResult {
        OK,
        ALREADY_EXISTS,
        FAILED,
    }

    /**
     * Two-step rename through a sibling staging name for case-only renames on
     * case-insensitive filesystems. Every move (staging, commit, rollback) uses
     * [renameNoReplace] so a concurrent writer creating either spelling during
     * staging is never overwritten. If commit fails and rollback cannot restore
     * [source] without replacing an entry, the file remains staged and
     * [onStranded] is invoked before throwing.
     */
    fun renameViaStaging(
        source: File,
        target: File,
        parentDir: File,
        renameNoReplace: (File, File) -> RenameResult,
        nextStagingName: () -> String = { ".sb-rename-${UUID.randomUUID().toString().replace("-", "")}" },
        onStranded: (File) -> Unit = {},
    ) {
        var temp: File? = null
        for (attempt in 0 until MAX_STAGING_ATTEMPTS) {
            val candidate = File(parentDir, nextStagingName())
            when (renameNoReplace(source, candidate)) {
                RenameResult.OK -> {
                    temp = candidate
                    break
                }
                RenameResult.ALREADY_EXISTS -> continue
                RenameResult.FAILED -> throw IllegalStateException("Could not rename to ${target.name}")
            }
        }
        val staged = temp ?: throw IllegalStateException("Could not allocate temporary rename target")
        val commitResult = renameNoReplace(staged, target)
        if (commitResult != RenameResult.OK) {
            if (renameNoReplace(staged, source) != RenameResult.OK) {
                onStranded(staged)
                throw IllegalStateException(
                    "Could not rename to ${target.name}; rollback failed, file remains at ${staged.name}",
                )
            }
            if (commitResult == RenameResult.ALREADY_EXISTS) {
                throw IllegalStateException("${target.name} already exists")
            }
            throw IllegalStateException("Could not rename to ${target.name}")
        }
    }
}

/**
 * Exposes ServerBox's local files directory (`Paths.file`) and each installed
 * Linux system (`filesDir/linux/<system>`) as roots of the system file picker
 * and Files app (#1583), so files move between ServerBox and the rest of the
 * phone without a network server or broad storage permissions.
 *
 * Document IDs are `<rootId>:<path>`:
 * - `.files:<path>` serves `Paths.file` (`getExternalFilesDir(null)/file`,
 *   falling back to `app_flutter/file`, matching `fl_lib`'s `Paths.init`).
 * - `<system>:<guest path>` serves an installed Linux rootfs under
 *   `filesDir/linux/<system>` carrying the `.installed` marker.
 *
 * Every access resolves paths with [GuestPath], so links stay confined to
 * their root and neither a link nor a crafted ID reaches anything outside it.
 *
 * Only the system's picker can bind here: the manifest guards this provider
 * with `MANAGE_DOCUMENTS`, and another app gets a file only after the user
 * picks it there.
 */
class LinuxDocumentsProvider : DocumentsProvider() {
    companion object {
        private const val TAG = "LinuxDocumentsProvider"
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

        /**
         * Matches `fl_lib`'s `Paths.file` on Android (`Paths._getDoc` +
         * `fileInUserDocuments: false`): `getExternalFilesDir(null)/file`,
         * falling back to Flutter's `app_flutter/file` when external storage is
         * unavailable.
         */
        internal fun filesRootDir(context: Context): File {
            val base = context.getExternalFilesDir(null)
                ?: context.getDir("flutter", Context.MODE_PRIVATE)
            return File(base, "file")
        }

        /** Tells the picker the list of roots changed. */
        fun notifyRootsChanged(context: Context) {
            context.contentResolver.notifyChange(
                DocumentsContract.buildRootsUri(authority(context)),
                null,
            )
        }

        private fun isLinkPath(path: String): Boolean =
            try {
                OsConstants.S_ISLNK(Os.lstat(path).st_mode)
            } catch (_: ErrnoException) {
                false
            }

        /**
         * Tells the system file manager that ServerBox's local files directory
         * changed (at [rawPath] and its ancestors when given, or the files root
         * and root list when null/blank).
         */
        fun notifyFilesChanged(context: Context, rawPath: String? = null) {
            val cr = context.contentResolver
            val auth = authority(context)
            if (rawPath.isNullOrBlank()) {
                cr.notifyChange(DocumentsContract.buildRootsUri(auth), null)
                cr.notifyChange(
                    DocumentsContract.buildChildDocumentsUri(
                        auth,
                        LinuxDocumentsPolicy.DocId(LinuxDocumentsPolicy.FILES_ROOT_ID, "/").encoded,
                    ),
                    null,
                )
                return
            }
            if (!rawPath.startsWith("/") || rawPath.contains('\u0000')) return
            val rootDir = filesRootDir(context)
            if (isLinkPath(rootDir.path)) return
            val rootPaths = linkedSetOf(rootDir.absolutePath).apply {
                runCatching { rootDir.canonicalPath }.getOrNull()?.let(::add)
            }
            val targetPaths = linkedSetOf(rawPath).apply {
                runCatching { File(rawPath).canonicalPath }.getOrNull()?.let(::add)
            }
            for (docId in LinuxDocumentsPolicy.filesDocumentIdsForPaths(targetPaths, rootPaths)) {
                cr.notifyChange(DocumentsContract.buildChildDocumentsUri(auth, docId), null)
            }
        }
    }

    private val mutationLock = Any()
    private val container get() = File(context!!.filesDir, "linux")

    override fun onCreate() = true

    // --- Roots ---

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val cursor = MatrixCursor(projection ?: ROOT_PROJECTION)
        val ctx = context!!

        // Always offer ServerBox's local files root (`Paths.file`) first.
        val filesRoot = filesRootDir(ctx)
        val filesAvailable = (
            if (isDirectoryNoFollow(filesRoot.path)) {
                filesRoot.usableSpace
            } else {
                filesRoot.parentFile?.usableSpace ?: 0L
            }
            ).takeIf { it > 0L }
        cursor.newRow().apply {
            add(Root.COLUMN_ROOT_ID, LinuxDocumentsPolicy.FILES_ROOT_ID)
            add(
                Root.COLUMN_FLAGS,
                Root.FLAG_SUPPORTS_CREATE or
                    Root.FLAG_SUPPORTS_IS_CHILD or
                    Root.FLAG_LOCAL_ONLY,
            )
            add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
            add(Root.COLUMN_TITLE, ctx.getString(R.string.app_name))
            add(Root.COLUMN_SUMMARY, ctx.getString(R.string.documents_files_label))
            add(
                Root.COLUMN_DOCUMENT_ID,
                LinuxDocumentsPolicy.DocId(LinuxDocumentsPolicy.FILES_ROOT_ID, "/").encoded,
            )
            add(Root.COLUMN_AVAILABLE_BYTES, filesAvailable)
        }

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
                add(Root.COLUMN_DOCUMENT_ID, LinuxDocumentsPolicy.DocId(system, "/").encoded)
                add(Root.COLUMN_AVAILABLE_BYTES, root.usableSpace.takeIf { it > 0L })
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
        val rootPath = rootPathFor(doc, createFilesRootIfMissing = doc.path == "/")
        val raw = resolve(doc, followLast = false, rootPath = rootPath)
        if (!exists(raw.path)) throw FileNotFoundException(documentId)
        val cursor = MatrixCursor(projection ?: DOCUMENT_PROJECTION)
        addRow(cursor, doc, raw, rootPath)
        return cursor
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val parent = parse(parentDocumentId)
        val rootPath = rootPathFor(parent, createFilesRootIfMissing = parent.path == "/")
        val dir = resolve(parent, followLast = true, rootPath = rootPath)
        if (!isDirectoryNoFollow(dir.path)) throw FileNotFoundException(parentDocumentId)
        val cursor = MatrixCursor(projection ?: DOCUMENT_PROJECTION)
        // The root's own top, however it was reached: a link to `/` is one.
        val atTop = dir.path == rootPath
        for (name in dir.list().orEmpty().sorted()) {
            // The Linux rootfs's own bookkeeping, hidden from the guest's `ls` as well.
            if (!parent.isFiles && atTop && name == MARKER) continue
            try {
                val child = parent.child(name)
                val raw = resolve(child, followLast = false, rootPath = rootPath)
                if (!exists(raw.path)) continue
                addRow(cursor, child, raw, rootPath)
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
                // Serialize create-mode resolution and open with renameDocument so rename
                // cannot race a newly created target.
                synchronized(mutationLock) {
                    val rootPath = rootPathFor(
                        doc,
                        createFilesRootIfMissing = doc.path != "/" && GuestPath.parent(doc.path) == "/",
                    )
                    val raw = resolve(doc, followLast = false, rootPath = rootPath)
                    val file = resolve(doc, followLast = true, rootPath = rootPath)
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
                val rootPath = rootPathFor(doc, createFilesRootIfMissing = false)
                val file = resolve(doc, followLast = true, rootPath = rootPath)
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
            if (didCreate || truncates) {
                notifyChildren(doc.parent())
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
            if (parent.rootId != doc.rootId) return@runCatching false
            val rootPath = rootPathFor(parent, createFilesRootIfMissing = false)
            GuestPath.isWithin(
                resolve(parent, followLast = true, rootPath = rootPath).path,
                resolve(doc, followLast = true, rootPath = rootPath).path,
            )
        }.getOrDefault(false)

    override fun createDocument(
        parentDocumentId: String,
        mimeType: String,
        displayName: String,
    ): String = synchronized(mutationLock) {
        val parent = parse(parentDocumentId)
        val rootPath = rootPathFor(parent, createFilesRootIfMissing = parent.path == "/")
        val dir = resolve(parent, followLast = true, rootPath = rootPath)
        if (!isDirectoryNoFollow(dir.path)) throw FileNotFoundException(parentDocumentId)
        val base = LinuxDocumentsPolicy.checkName(displayName)
        var attempt = 0
        while (attempt < MAX_CREATE_ATTEMPTS) {
            val name = LinuxDocumentsPolicy.nextCandidateName(base, attempt)
            val target = File(dir, name)
            if (LinuxDocumentsPolicy.isProtectedMarker(parent, target.path, rootPath, MARKER) || exists(target.path)) {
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
                return@synchronized parent.child(name).encoded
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
        val rootPath = rootPathFor(doc, createFilesRootIfMissing = false)
        val target = resolve(doc, followLast = false, rootPath = rootPath)
        if (!exists(target.path)) throw FileNotFoundException(documentId)
        LinuxDocumentsPolicy.deleteTree(target, ::isLink, ::exists)
        notifyChildren(doc.parent())
    }

    override fun renameDocument(documentId: String, displayName: String): String? = synchronized(mutationLock) {
        val doc = parse(documentId)
        if (doc.path == "/") throw UnsupportedOperationException("Cannot rename the root")
        val rootPath = rootPathFor(doc, createFilesRootIfMissing = false)
        val file = resolve(doc, followLast = false, rootPath = rootPath)
        if (!exists(file.path)) throw FileNotFoundException(documentId)
        val name = LinuxDocumentsPolicy.checkName(displayName)
        // Return null for a no-op so Android keeps existing URI grants for the unchanged ID.
        if (name == file.name) return@synchronized null
        val parentDir = file.parentFile ?: throw IllegalStateException("Cannot resolve parent directory")
        val target = File(parentDir, name)
        if (LinuxDocumentsPolicy.isProtectedMarker(doc, target.path, rootPath, MARKER)) {
            throw IllegalArgumentException("Invalid name: $displayName")
        }
        val parent = doc.parent()
        if (exists(target.path)) {
            val isCaseOnlySameFile = LinuxDocumentsPolicy.isCaseOnlySameFileRename(
                oldName = file.name,
                newName = name,
                siblingNames = parentDir.list().orEmpty().asIterable(),
                oldId = fileIdentity(file.path),
                targetId = fileIdentity(target.path),
            )
            if (!isCaseOnlySameFile) throw IllegalStateException("$name already exists")
            LinuxDocumentsPolicy.renameViaStaging(
                source = file,
                target = target,
                parentDir = parentDir,
                renameNoReplace = ::renameNoReplace,
                onStranded = { stranded ->
                    Log.e(TAG, "Case-only rename rollback failed for ${doc.encoded}; file remains at ${stranded.name}")
                    runCatching { notifyChildren(parent) }
                },
            )
        } else {
            when (renameNoReplace(file, target)) {
                LinuxDocumentsPolicy.RenameResult.OK -> Unit
                LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS ->
                    throw IllegalStateException("$name already exists")
                LinuxDocumentsPolicy.RenameResult.FAILED ->
                    throw IllegalStateException("Could not rename to $name")
            }
        }
        notifyChildren(parent)
        return@synchronized parent.child(name).encoded
    }

    private fun renameNoReplace(from: File, to: File): LinuxDocumentsPolicy.RenameResult =
        when (NativeFs.renameNoReplace(from.path, to.path)) {
            NativeFs.RENAME_OK -> LinuxDocumentsPolicy.RenameResult.OK
            NativeFs.RENAME_ALREADY_EXISTS -> LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
            NativeFs.RENAME_FAILED -> LinuxDocumentsPolicy.RenameResult.FAILED
            null -> {
                try {
                    Os.lstat(to.path)
                    LinuxDocumentsPolicy.RenameResult.ALREADY_EXISTS
                } catch (e: ErrnoException) {
                    if (e.errno != OsConstants.ENOENT) {
                        LinuxDocumentsPolicy.RenameResult.FAILED
                    } else if (from.renameTo(to)) {
                        LinuxDocumentsPolicy.RenameResult.OK
                    } else {
                        LinuxDocumentsPolicy.RenameResult.FAILED
                    }
                }
            }
            else -> LinuxDocumentsPolicy.RenameResult.FAILED
        }

    // --- Helpers ---

    private fun parse(documentId: String): LinuxDocumentsPolicy.DocId =
        LinuxDocumentsPolicy.parseDocumentId(documentId, ::isSystem)
            ?: throw FileNotFoundException(documentId)

    private fun ensureFilesRoot(createIfMissing: Boolean): File {
        val root = filesRootDir(context!!)
        if (isLink(root.path)) {
            throw FileNotFoundException("Files root cannot be a symlink")
        }
        if (isDirectoryNoFollow(root.path)) return root
        if (!createIfMissing) throw FileNotFoundException("Files root does not exist")
        return synchronized(mutationLock) {
            if (isLink(root.path)) {
                throw FileNotFoundException("Files root cannot be a symlink")
            }
            if (!exists(root.path)) {
                root.mkdirs()
            }
            if (!isDirectoryNoFollow(root.path)) {
                throw FileNotFoundException("Cannot create files root")
            }
            root
        }
    }

    private fun rootPathFor(doc: LinuxDocumentsPolicy.DocId, createFilesRootIfMissing: Boolean): String =
        if (doc.isFiles) {
            ensureFilesRoot(createIfMissing = createFilesRootIfMissing).path
        } else {
            File(container, doc.rootId).path
        }

    private fun rootSummary(rootId: String): String =
        if (LinuxDocumentsPolicy.isFilesRoot(rootId)) {
            context!!.getString(R.string.documents_files_label)
        } else {
            label(rootId)
        }

    private fun resolve(
        doc: LinuxDocumentsPolicy.DocId,
        followLast: Boolean,
        rootPath: String,
    ): File {
        val host = GuestPath.resolve(rootPath, doc.path, followLast, ::readLink)
            ?: throw FileNotFoundException("Too many links: ${doc.encoded}")
        // For Linux systems, the marker is the app's, however it is named —
        // `/.installed`, or through a link to `/` — and deleting it uninstalls
        // the system.
        if (LinuxDocumentsPolicy.isProtectedMarker(doc, host, rootPath, MARKER)) {
            throw FileNotFoundException(doc.encoded)
        }
        return File(host)
    }

    private fun addRow(
        cursor: MatrixCursor,
        doc: LinuxDocumentsPolicy.DocId,
        rawFile: File,
        rootPath: String,
    ) {
        // What a link points to is what the picker shows, so `/bin` opens as a
        // directory. A dangling link stays non-writable so the user can delete it
        // when browsing directly; tree grants still confine via `isChildDocument`.
        val file = resolve(doc, followLast = true, rootPath = rootPath)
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
            add(Document.COLUMN_DOCUMENT_ID, doc.encoded)
            add(Document.COLUMN_DISPLAY_NAME, if (doc.path == "/") rootSummary(doc.rootId) else GuestPath.name(doc.path))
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

    private fun childrenUri(parent: LinuxDocumentsPolicy.DocId) =
        DocumentsContract.buildChildDocumentsUri(authority(context!!), parent.encoded)

    private fun notifyChildren(parent: LinuxDocumentsPolicy.DocId) {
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

    private fun isDirectoryNoFollow(path: String): Boolean =
        try {
            LinuxDocumentsPolicy.isDirectoryMode(Os.lstat(path).st_mode)
        } catch (_: ErrnoException) {
            false
        }

    private fun isRegularFileNoFollow(path: String): Boolean =
        try {
            LinuxDocumentsPolicy.isRegularFileMode(Os.lstat(path).st_mode)
        } catch (_: ErrnoException) {
            false
        }

    private fun fileIdentity(path: String): LinuxDocumentsPolicy.FileIdentity? =
        try {
            val st = Os.lstat(path)
            LinuxDocumentsPolicy.FileIdentity(st.st_dev, st.st_ino)
        } catch (_: ErrnoException) {
            null
        }

    private fun isLink(path: String): Boolean = isLinkPath(path)

    /** Whether anything is at [path], a dangling link included. */
    private fun exists(path: String): Boolean =
        try {
            Os.lstat(path)
            true
        } catch (_: ErrnoException) {
            false
        }
}
