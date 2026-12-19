package tech.lolli.toolbox.incoming

import android.content.ContentResolver
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.OperationCanceledException
import android.os.Process
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import android.util.Log
import java.io.File
import java.io.FileDescriptor
import java.io.IOException
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.LockSupport

/**
 * Files another app handed over (a share, a drop), copied in while the grant
 * to read them lasts.
 *
 * Copied rather than passed on as URIs or descriptors: a drop's grant ends
 * with `DragAndDropPermissions.release`, a share's with the activity, and the
 * transfer that reads the file runs later, on another isolate, and asks for it
 * by path. Some providers hand out pipes, which have no size and cannot be
 * read twice.
 *
 * Each batch gets a directory of its own under [DIR], which the Dart side
 * deletes once its transfers end; [purgeStale] takes what a killed process
 * left behind.
 */
object IncomingFiles {
    private const val TAG = "IncomingFiles"
    const val DIR = "incoming"

    const val MAX_NAME_BYTES = 255
    const val MAX_EXT_BYTES = 32
    const val MAX_URIS = 100
    const val MAX_FILE_BYTES = 2L * 1024 * 1024 * 1024
    const val MAX_BATCH_BYTES = 4L * 1024 * 1024 * 1024

    /** Kept free on top of what the files need, so a copy cannot fill the disk. */
    private const val SPACE_MARGIN = 64L * 1024 * 1024
    private const val SPACE_CHECK_INTERVAL = 4L * 1024 * 1024

    private const val READ_POLL_SLICE_MS = 1000
    private const val ZERO_READ_BACKOFF_NANOS = 5_000_000L
    private const val READ_IDLE_TIMEOUT_MS = 60_000L
    private const val MAX_COPY_DURATION_MS = 15L * 60 * 1000
    private const val MAX_DROP_COPY_DURATION_MS = 5L * 60 * 1000
    private const val PER_USER_RANGE = 100_000

    private const val STALE_MS = 24L * 60 * 60 * 1000

    private val USER_ID_PREFIX = Regex("^(\\d+)@")
    private val shareCopyThreadIds = AtomicInteger(0)
    private val dropCopyThreadIds = AtomicInteger(0)
    private val cleanupThreadIds = AtomicInteger(0)

    /** Separate bounded executors so slow drops cannot starve incoming shares. */
    val copyExecutor: ThreadPoolExecutor = newCopyExecutor("incoming-share-copy", shareCopyThreadIds)
    val dropExecutor: ThreadPoolExecutor = newCopyExecutor("incoming-drop-copy", dropCopyThreadIds)

    /** Single daemon worker for off-main-thread batch deletions. */
    private val cleanupExecutor: ThreadPoolExecutor = ThreadPoolExecutor(
        1,
        1,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(64),
        daemonFactory("incoming-cleanup", cleanupThreadIds),
    ).apply { allowCoreThreadTimeOut(true) }

    class Batch(val dir: File, val paths: List<String>)

    internal data class ParsedAuthority(val userId: Int?, val authority: String)

    /**
     * Copies [uris] into a new batch directory. All or nothing: a failure
     * removes what was copied and throws.
     */
    @Throws(IOException::class, SecurityException::class)
    fun copy(
        context: Context,
        uris: List<Uri>,
        isCancelled: () -> Boolean = { false },
        maxDurationMs: Long = MAX_COPY_DURATION_MS,
    ): Batch {
        if (uris.isEmpty()) throw IOException("no files")
        if (uris.size > MAX_URIS) throw IOException("too many files: ${uris.size}")
        val deadlineNanos = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(maxDurationMs)
        val resolver = context.contentResolver
        val metas = ArrayList<Meta>(uris.size)
        for (uri in uris) {
            checkCopyState(isCancelled, deadlineNanos)
            refuseUnsafe(context, uri)
            metas.add(meta(resolver, uri, isCancelled, deadlineNanos))
        }
        for (m in metas) {
            val size = m.size ?: continue
            if (size > MAX_FILE_BYTES) throw IOException("file too large: $size bytes")
        }
        val root = File(context.cacheDir, DIR)
        val known = sumKnownBytesSaturating(metas.map { it.size })
        if (known > MAX_BATCH_BYTES) {
            throw IOException("batch too large: $known bytes")
        }
        if (!hasEnoughSpace(known, context.cacheDir.usableSpace)) {
            throw IOException("not enough space for $known bytes")
        }
        val dir = File(root, UUID.randomUUID().toString())
        if (!dir.mkdirs()) throw IOException("mkdir ${dir.path}")
        val totalCopied = LongArray(1)
        try {
            val taken = mutableSetOf<String>()
            val paths = uris.mapIndexed { i, uri ->
                checkCopyState(isCancelled, deadlineNanos)
                if (dir.usableSpace < SPACE_MARGIN) throw IOException("out of space")
                val out = File(dir, unique(sanitize(metas[i].name ?: uri.lastPathSegment), taken))
                copyOne(resolver, uri, out, dir, totalCopied, isCancelled, deadlineNanos)
                out.path
            }
            return Batch(dir, paths)
        } catch (e: Throwable) {
            deleteTree(dir)
            throw e
        }
    }

    internal const val DROP_COPY_TIMEOUT_MS = MAX_DROP_COPY_DURATION_MS

    private fun copyOne(
        resolver: ContentResolver,
        uri: Uri,
        out: File,
        dir: File,
        totalCopied: LongArray,
        isCancelled: () -> Boolean,
        deadlineNanos: Long,
    ) {
        val signal = CancellationSignal()
        val afd = try {
            resolver.openAssetFileDescriptor(uri, "r", signal)
        } catch (e: OperationCanceledException) {
            throw IOException("copy cancelled", e)
        } ?: throw IOException("no stream for $uri")
        afd.use { descriptor ->
            val pollFd = descriptor.parcelFileDescriptor?.fileDescriptor
            descriptor.createInputStream().use { src ->
                out.outputStream().use { dst ->
                    copyBounded(
                        src = src,
                        dst = dst,
                        usableSpace = { dir.usableSpace },
                        totalCopied = totalCopied,
                        awaitInput = pollFd?.let { fd ->
                            { awaitReadable(fd, signal, isCancelled, deadlineNanos) }
                        },
                        onCancel = { signal.cancel() },
                        isCancelled = isCancelled,
                        deadlineNanos = deadlineNanos,
                    )
                }
            }
        }
    }

    /** Watches free space, byte caps, cancellation, zero-byte loops, and idle pipe reads while copying. */
    internal fun copyBounded(
        src: java.io.InputStream,
        dst: java.io.OutputStream,
        usableSpace: () -> Long,
        totalCopied: LongArray,
        awaitInput: (() -> Boolean)? = null,
        onCancel: () -> Unit = {},
        isCancelled: () -> Boolean = { false },
        deadlineNanos: Long = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(MAX_COPY_DURATION_MS),
        idleTimeoutMs: Long = READ_IDLE_TIMEOUT_MS,
        maxFileBytes: Long = MAX_FILE_BYTES,
        maxBatchBytes: Long = MAX_BATCH_BYTES,
        marginBytes: Long = SPACE_MARGIN,
        spaceCheckInterval: Long = SPACE_CHECK_INTERVAL,
        nowNanos: () -> Long = System::nanoTime,
        parkNanos: (Long) -> Unit = LockSupport::parkNanos,
    ) {
        val buf = ByteArray(256 * 1024)
        var sinceCheck = 0L
        var fileBytes = 0L
        var canPoll = awaitInput != null
        val idleTimeoutNanos = TimeUnit.MILLISECONDS.toNanos(idleTimeoutMs)
        var idleSinceNanos = nowNanos()
        while (true) {
            checkCopyState(isCancelled, deadlineNanos, onCancel, nowNanos)
            if (canPoll && awaitInput != null) {
                canPoll = awaitInput()
            }
            val n = src.read(buf)
            if (n < 0) return
            if (n == 0) {
                if (nowNanos() - idleSinceNanos >= idleTimeoutNanos) {
                    onCancel()
                    throw IOException("read timed out")
                }
                parkNanos(ZERO_READ_BACKOFF_NANOS)
                continue
            }
            idleSinceNanos = nowNanos()
            fileBytes = saturatingAdd(fileBytes, n.toLong())
            if (fileBytes > maxFileBytes) throw IOException("file exceeds limit")
            totalCopied[0] = saturatingAdd(totalCopied[0], n.toLong())
            if (totalCopied[0] > maxBatchBytes) throw IOException("batch exceeds limit")
            dst.write(buf, 0, n)
            sinceCheck += n
            if (sinceCheck >= spaceCheckInterval) {
                sinceCheck = 0
                if (usableSpace() < marginBytes) throw IOException("out of space")
            }
        }
    }

    /**
     * Waits for [fd] to become readable or hit EOF, checking cancellation every slice.
     * Returns false if `poll(2)` is unsupported on this descriptor so reading falls back.
     */
    private fun awaitReadable(
        fd: FileDescriptor,
        signal: CancellationSignal,
        isCancelled: () -> Boolean,
        deadlineNanos: Long,
    ): Boolean {
        val poll = StructPollfd().apply {
            this.fd = fd
            events = OsConstants.POLLIN.toShort()
        }
        val fds = arrayOf(poll)
        val idleDeadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(READ_IDLE_TIMEOUT_MS)
        while (true) {
            checkCopyState(isCancelled, deadlineNanos, signal::cancel)
            val now = System.nanoTime()
            val remainingIdleMs = TimeUnit.NANOSECONDS.toMillis(idleDeadline - now)
            if (remainingIdleMs <= 0L) {
                signal.cancel()
                throw IOException("read timed out")
            }
            val timeoutMs = minOf(remainingIdleMs, READ_POLL_SLICE_MS.toLong()).toInt().coerceAtLeast(1)
            val ready = try {
                Os.poll(fds, timeoutMs)
            } catch (e: ErrnoException) {
                if (e.errno == OsConstants.EINTR) continue
                if (e.errno == OsConstants.ENOSYS || e.errno == OsConstants.EINVAL || e.errno == OsConstants.EPERM) {
                    return false
                }
                throw IOException("poll failed: ${e.message}", e)
            }
            if (ready > 0) return true
        }
    }

    private fun checkCopyState(
        isCancelled: () -> Boolean,
        deadlineNanos: Long,
        onCancel: (() -> Unit)? = null,
        nowNanos: () -> Long = System::nanoTime,
    ) {
        if (isCancelled()) {
            onCancel?.invoke()
            throw IOException("copy cancelled")
        }
        if (nowNanos() - deadlineNanos >= 0L) {
            onCancel?.invoke()
            throw IOException("copy timed out")
        }
    }

    /**
     * Refuses what would read this app's own data on another app's say-so.
     *
     * A `file://` URI is never sent legitimately since Android 7, and one
     * naming this app's private directory would be read with this app's
     * rights. A `content://` URI of a provider in this package is the same
     * thing by another route, including cross-profile `<userId>@authority`.
     * Providers installed only in another user profile cannot be resolved from
     * the current profile, so cross-profile authorities are checked against
     * this app's own declared authorities and package prefix before allowing.
     */
    private fun refuseUnsafe(context: Context, uri: Uri) {
        if (!uri.scheme.equals(ContentResolver.SCHEME_CONTENT, ignoreCase = true)) {
            throw SecurityException("refused scheme ${uri.scheme}")
        }
        val rawAuthority = uri.authority ?: throw SecurityException("no authority")
        val parsed = parseAuthority(rawAuthority)
            ?: throw SecurityException("refused authority $rawAuthority")
        val ownAuthorities = ownAuthorities(context)
        val myUid = Process.myUid()
        val myUserId = myUid / PER_USER_RANGE
        val provider = context.packageManager.resolveContentProvider(parsed.authority, 0)
        val allowed = isAuthorityAllowed(
            parsed = parsed,
            myPackage = context.packageName,
            myUserId = myUserId,
            myUid = myUid,
            ownAuthorities = ownAuthorities,
            resolvedPackage = provider?.packageName,
            resolvedUid = provider?.applicationInfo?.uid,
        )
        if (!allowed) {
            throw SecurityException("refused authority $rawAuthority")
        }
    }

    internal fun parseAuthority(rawAuthority: String): ParsedAuthority? {
        if (rawAuthority.isBlank()) return null
        val match = USER_ID_PREFIX.find(rawAuthority)
        val userId = if (match != null) {
            match.groupValues[1].toIntOrNull() ?: return null
        } else {
            null
        }
        val stripped = if (match != null) rawAuthority.substring(match.range.last + 1) else rawAuthority
        if (stripped.isEmpty() || stripped.contains('@') || stripped.contains('/') || stripped.contains(':')) {
            return null
        }
        return ParsedAuthority(userId, stripped)
    }

    internal fun isAuthorityAllowed(
        parsed: ParsedAuthority,
        myPackage: String,
        myUserId: Int,
        myUid: Int,
        ownAuthorities: Set<String>,
        resolvedPackage: String?,
        resolvedUid: Int?,
    ): Boolean {
        val lower = parsed.authority.lowercase()
        val myPkgLower = myPackage.lowercase()
        if (lower in ownAuthorities || lower == myPkgLower || lower.startsWith("$myPkgLower.")) {
            return false
        }
        if (resolvedPackage != null) {
            return resolvedPackage != myPackage && resolvedUid != myUid
        }
        // Only permit unresolved authorities when they explicitly target another user profile.
        return parsed.userId != null && parsed.userId != myUserId
    }

    private fun ownAuthorities(context: Context): Set<String> = try {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.packageManager.getPackageInfo(
                context.packageName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_PROVIDERS.toLong()),
            )
        } else {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PROVIDERS)
        }
        buildSet {
            for (provider in info.providers.orEmpty()) {
                val raw = provider.authority ?: continue
                for (part in raw.split(';')) {
                    val trimmed = part.trim().lowercase()
                    if (trimmed.isNotEmpty()) add(trimmed)
                }
            }
        }
    } catch (_: Exception) {
        emptySet()
    }

    internal fun normalizeDeclaredSize(size: Long): Long? = size.takeIf { it >= 0L }

    internal fun sumKnownBytesSaturating(sizes: Iterable<Long?>): Long {
        var total = 0L
        for (size in sizes) {
            if (size == null || size < 0L) continue
            total = saturatingAdd(total, size)
        }
        return total
    }

    internal fun saturatingAdd(a: Long, b: Long): Long {
        if (b <= 0L) return a
        return if (Long.MAX_VALUE - a < b) Long.MAX_VALUE else a + b
    }

    internal fun hasEnoughSpace(
        knownBytes: Long,
        usableBytes: Long,
        marginBytes: Long = SPACE_MARGIN,
    ): Boolean {
        if (knownBytes < 0L || usableBytes < marginBytes) return false
        return knownBytes <= usableBytes - marginBytes
    }

    internal fun isStale(lastModified: Long, cutoff: Long): Boolean =
        lastModified > 0L && lastModified < cutoff

    private class Meta(val name: String?, val size: Long?)

    private fun meta(
        resolver: ContentResolver,
        uri: Uri,
        isCancelled: () -> Boolean,
        deadlineNanos: Long,
    ): Meta {
        val signal = CancellationSignal()
        return try {
            checkCopyState(isCancelled, deadlineNanos, signal::cancel)
            resolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null,
                null,
                null,
                signal,
            )?.use { c ->
                if (!c.moveToFirst()) return@use null
                val name = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    .takeIf { it >= 0 && !c.isNull(it) }?.let { c.getString(it) }
                val size = c.getColumnIndex(OpenableColumns.SIZE)
                    .takeIf { it >= 0 && !c.isNull(it) }?.let { normalizeDeclaredSize(c.getLong(it)) }
                Meta(name, size)
            } ?: Meta(null, null)
        } catch (e: OperationCanceledException) {
            throw IOException("copy cancelled", e)
        } catch (e: IOException) {
            throw e
        } catch (_: Exception) {
            Meta(null, null)
        }
    }

    /** One path segment, whatever the sender called it. */
    fun sanitize(raw: String?): String {
        val base = raw.orEmpty()
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .filterNot(::isUnsafeNameChar)
            .trim()
        val name = if (base.isEmpty() || base == "." || base == "..") "file" else base
        return truncateUtf8(name, MAX_NAME_BYTES)
    }

    private fun isUnsafeNameChar(ch: Char): Boolean {
        val code = ch.code
        return code < 0x20 ||
            code == 0x7F ||
            code in 0x80..0x9F ||
            code == 0x061C ||
            code == 0x200E ||
            code == 0x200F ||
            code == 0x2028 ||
            code == 0x2029 ||
            code in 0x202A..0x202E ||
            code in 0x2066..0x2069 ||
            code == 0xFEFF
    }

    internal fun splitExtension(name: String, maxExtBytes: Int = MAX_EXT_BYTES): Pair<String, String> {
        val dot = name.lastIndexOf('.')
        if (dot > 0) {
            val ext = name.substring(dot)
            if (ext.toByteArray(Charsets.UTF_8).size <= maxExtBytes) {
                return name.substring(0, dot) to ext
            }
        }
        return name to ""
    }

    /** At most [max] UTF-8 bytes, cut on code-point boundaries before the extension. */
    internal fun truncateUtf8(name: String, max: Int): String {
        if (max <= 0 || name.isEmpty()) return ""
        if (name.toByteArray(Charsets.UTF_8).size <= max) return name
        val (stem, ext) = splitExtension(name, maxExtBytes = minOf(MAX_EXT_BYTES, max))
        val extBytes = ext.toByteArray(Charsets.UTF_8).size
        if (extBytes >= max) return takeUtf8Prefix(ext, max)
        return takeUtf8Prefix(stem, max - extBytes) + ext
    }

    /** Returns the longest prefix of [text] fitting in [maxBytes] UTF-8 bytes without splitting surrogate pairs. */
    internal fun takeUtf8Prefix(text: String, maxBytes: Int): String {
        if (maxBytes <= 0 || text.isEmpty()) return ""
        var used = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            val cpBytes = utf8ByteCount(cp)
            if (used + cpBytes > maxBytes) break
            used += cpBytes
            i += Character.charCount(cp)
        }
        return text.substring(0, i)
    }

    private fun utf8ByteCount(codePoint: Int): Int = when {
        codePoint <= 0x7F -> 1
        codePoint <= 0x7FF -> 2
        codePoint <= 0xFFFF -> 3
        else -> 4
    }

    /** Formats [name] with ` (n)` before the extension while staying within [maxBytes] UTF-8 bytes. */
    internal fun numberedName(name: String, n: Int, maxBytes: Int = MAX_NAME_BYTES): String {
        val (stem, ext) = splitExtension(name, maxExtBytes = minOf(MAX_EXT_BYTES, maxBytes / 2))
        val suffix = " ($n)"
        val tail = "$suffix$ext"
        val tailBytes = tail.toByteArray(Charsets.UTF_8).size
        if (tailBytes > maxBytes) {
            return takeUtf8Prefix(suffix, maxBytes)
        }
        val prefix = takeUtf8Prefix(stem, maxBytes - tailBytes).trimEnd()
        return "$prefix$tail"
    }

    /** [name], or `name (2).ext` and onwards when the batch already has it. */
    fun unique(name: String, taken: MutableSet<String>): String {
        val normalized = truncateUtf8(name, MAX_NAME_BYTES)
        if (taken.add(normalized)) return normalized
        var n = 2
        while (n < Int.MAX_VALUE) {
            val candidate = numberedName(normalized, n, MAX_NAME_BYTES)
            if (taken.add(candidate)) return candidate
            n++
        }
        throw IllegalStateException("Could not allocate unique name for $normalized")
    }

    /** Removes [dir] if it is one of this app's batches, and nothing else. */
    fun discardBatch(context: Context, dir: File) {
        try {
            val root = File(context.cacheDir, DIR).canonicalFile
            if (isSymlink(dir.path)) {
                if (dir.parentFile?.canonicalFile == root) dir.delete()
                return
            }
            if (dir.canonicalFile.parentFile == root) deleteTree(dir)
        } catch (e: IOException) {
            Log.w(TAG, "discardBatch failed for ${dir.path}", e)
        }
    }

    /** Queues [dir] for off-main-thread removal. */
    fun discardBatchAsync(context: Context, dir: File) {
        val appContext = context.applicationContext
        try {
            cleanupExecutor.execute { discardBatch(appContext, dir) }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            Log.w(TAG, "cleanup queue full; deferring ${dir.path} to purgeStale")
        }
    }

    /** Queues removal of unique batch directories containing [paths]. */
    fun discardPathsAsync(context: Context, paths: Collection<String>) {
        if (paths.isEmpty()) return
        val dirs = paths.mapNotNull { path ->
            path.takeIf { it.isNotBlank() }?.let { File(it).parentFile }
        }.toSet()
        if (dirs.isEmpty()) return
        val appContext = context.applicationContext
        try {
            cleanupExecutor.execute {
                for (dir in dirs) discardBatch(appContext, dir)
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            Log.w(TAG, "cleanup queue full; deferring ${dirs.size} batch(es) to purgeStale")
        }
    }

    /** Batches older than a day: their transfers ended in a process now gone. */
    fun purgeStale(context: Context) {
        val root = File(context.cacheDir, DIR)
        val cutoff = System.currentTimeMillis() - STALE_MS
        root.listFiles()?.forEach {
            if (isSymlink(it.path)) {
                it.delete()
            } else if (isStale(it.lastModified(), cutoff)) {
                deleteTree(it)
            }
        }
    }

    /**
     * A batch is flat: files this wrote, nothing to descend into. Links are
     * removed as links without listing or traversing what they name.
     */
    internal fun deleteTree(dir: File, isLink: (String) -> Boolean = ::isSymlink) {
        if (isLink(dir.path)) {
            dir.delete()
            return
        }
        dir.listFiles()?.forEach { it.delete() }
        dir.delete()
    }

    private fun isSymlink(path: String): Boolean =
        try {
            OsConstants.S_ISLNK(Os.lstat(path).st_mode)
        } catch (_: ErrnoException) {
            false
        }

    private fun newCopyExecutor(prefix: String, ids: AtomicInteger): ThreadPoolExecutor =
        ThreadPoolExecutor(
            2,
            2,
            30L,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(16),
            daemonFactory(prefix, ids),
        ).apply { allowCoreThreadTimeOut(true) }

    private fun daemonFactory(prefix: String, ids: AtomicInteger): ThreadFactory =
        ThreadFactory { runnable ->
            Thread(runnable, "$prefix-${ids.incrementAndGet()}").apply { isDaemon = true }
        }
}
