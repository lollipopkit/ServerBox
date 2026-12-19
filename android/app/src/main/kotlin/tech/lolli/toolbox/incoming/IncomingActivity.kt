package tech.lolli.toolbox.incoming

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.os.Process
import android.util.Log
import android.widget.ProgressBar
import android.widget.Toast
import androidx.core.content.IntentCompat
import org.json.JSONArray
import org.json.JSONObject
import tech.lolli.toolbox.MainActivity
import tech.lolli.toolbox.R
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Pure intent-routing policy extracted for JVM unit tests. */
internal object IncomingIntentPolicy {
    sealed class Result<out T> {
        data object Empty : Result<Nothing>()
        data object PermissionMissing : Result<Nothing>()
        data class Text(val text: String) : Result<Nothing>()
        data class Files<T>(val uris: List<T>) : Result<T>()
        data class TooMany(val count: Int) : Result<Nothing>()
    }

    fun <T> extract(
        action: String?,
        hasReadGrantFlag: Boolean,
        extraProcessText: String?,
        extraText: String?,
        extraStreams: List<T>,
        clipUris: List<T>,
        clipOverflow: Boolean = false,
        clipItemCount: Int = clipUris.size,
        maxUris: Int = IncomingFiles.MAX_URIS,
    ): Result<T> = when (action) {
        Intent.ACTION_PROCESS_TEXT ->
            extraProcessText?.takeIf { it.isNotBlank() }?.let { Result.Text(it) } ?: Result.Empty
        Intent.ACTION_SEND -> {
            val hasGrantedClipFiles = hasReadGrantFlag && (clipUris.isNotEmpty() || clipOverflow)
            if (extraStreams.isEmpty() && !hasGrantedClipFiles && !extraText.isNullOrBlank()) {
                Result.Text(extraText)
            } else {
                extractGrantedFiles(hasReadGrantFlag, extraStreams, clipUris, clipOverflow, clipItemCount, maxUris)
            }
        }
        Intent.ACTION_SEND_MULTIPLE ->
            extractGrantedFiles(hasReadGrantFlag, extraStreams, clipUris, clipOverflow, clipItemCount, maxUris)
        else -> Result.Empty
    }

    private fun <T> extractGrantedFiles(
        hasReadGrantFlag: Boolean,
        extraStreams: List<T>,
        clipUris: List<T>,
        clipOverflow: Boolean,
        clipItemCount: Int,
        maxUris: Int,
    ): Result<T> {
        // Android only grants Intent read permissions for URIs carried in clipData
        // (EXTRA_STREAM is migrated into clipData when the sender sets the flag).
        if (!hasReadGrantFlag) {
            return if (extraStreams.isNotEmpty() || clipUris.isNotEmpty() || clipOverflow) {
                Result.PermissionMissing
            } else {
                Result.Empty
            }
        }
        if (clipOverflow) return Result.TooMany(clipItemCount)
        if (clipUris.isEmpty()) return Result.Empty
        val allowed = clipUris.toSet()
        val deduped = LinkedHashSet<T>()
        val source = if (extraStreams.isNotEmpty()) extraStreams else clipUris
        for (uri in source) {
            if (uri !in allowed) continue
            deduped.add(uri)
            if (deduped.size > maxUris) return Result.TooMany(deduped.size)
        }
        return if (deduped.isEmpty()) Result.Empty else Result.Files(deduped.toList())
    }
}

/**
 * Where another app's share (`SEND`, `SEND_MULTIPLE`) or text selection
 * (`PROCESS_TEXT`) lands.
 *
 * Not `MainActivity` itself: an app starts these in its own task, where a
 * `singleTop` activity is created afresh — a second `MainActivity`, with a
 * second engine running a second `main()` against the same stores. This one is
 * translucent, reads what was sent while it holds the grant to, leaves it in
 * [IncomingInbox], and brings the app's own task forward with
 * [ACTION_DELIVER].
 */
class IncomingActivity : Activity() {
    private val cancelled = AtomicBoolean(false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreation would read the same intent again.
        if (savedInstanceState != null) {
            finish()
            return
        }
        when (val incoming = resolveIntent(intent)) {
            is IncomingIntentPolicy.Result.Empty -> finish()
            is IncomingIntentPolicy.Result.PermissionMissing -> {
                Log.w(TAG, "refused share without read-grant flag")
                showFailedToast()
                finish()
            }
            is IncomingIntentPolicy.Result.Text -> {
                deliver(JSONObject().put("kind", "text").put("text", incoming.text))
                finish()
            }
            is IncomingIntentPolicy.Result.TooMany -> {
                Log.w(TAG, "refused share exceeding ${IncomingFiles.MAX_URIS} files")
                showFailedToast()
                finish()
            }
            is IncomingIntentPolicy.Result.Files -> startCopy(incoming.uris)
        }
    }

    override fun onDestroy() {
        cancelled.set(true)
        super.onDestroy()
    }

    private fun startCopy(uris: List<Uri>) {
        setContentView(ProgressBar(this).apply { isIndeterminate = true })
        val appContext = applicationContext
        val pid = Process.myPid()
        val uid = Process.myUid()
        try {
            IncomingFiles.copyAsync(
                context = appContext,
                executor = IncomingFiles.copyExecutor,
                uris = uris,
                isCancelled = cancelled::get,
                onBeforeCopy = {
                    val missingPermission = uris.any {
                        appContext.checkUriPermission(
                            it,
                            pid,
                            uid,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION,
                        ) != PackageManager.PERMISSION_GRANTED
                    }
                    if (missingPermission) throw SecurityException("missing read permission for incoming URI")
                },
                onComplete = { result ->
                    runOnUiThread {
                        if (cancelled.get() || isFinishing || isDestroyed) {
                            result.getOrNull()?.let { IncomingFiles.discardBatchAsync(appContext, it.dir) }
                            return@runOnUiThread
                        }
                        result.fold(
                            onSuccess = { batch ->
                                deliver(JSONObject().put("kind", "files").put("paths", JSONArray(batch.paths)))
                            },
                            onFailure = {
                                Log.w(TAG, "copy failed", it)
                                showFailedToast()
                            },
                        )
                        finish()
                    }
                },
            )
        } catch (e: RejectedExecutionException) {
            Log.w(TAG, "copy executor full", e)
            showFailedToast()
            finish()
        }
    }

    private fun deliver(payload: JSONObject) {
        val appContext = applicationContext
        val token = IncomingInbox.stage(payload.toString())
        if (token == null) {
            Log.w(TAG, "incoming inbox full")
            showFailedToast()
            return
        }
        // Reordered rather than cleared to: what is above `MainActivity` in
        // its task (a sign-in in progress, a picker awaiting its result) stays.
        try {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .setAction(ACTION_DELIVER)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
            )
            IncomingInbox.commit(appContext, token)
        } catch (e: RuntimeException) {
            Log.w(TAG, "failed to launch MainActivity", e)
            IncomingInbox.rollback(appContext, token)
            showFailedToast()
        }
    }

    private fun showFailedToast() {
        if (!isFinishing && !isDestroyed) {
            Toast.makeText(this, R.string.incoming_failed, Toast.LENGTH_LONG).show()
        }
    }

    private fun resolveIntent(intent: Intent): IncomingIntentPolicy.Result<Uri> = try {
        val hasReadGrant = (intent.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0
        val extraStreams = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(
                IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java),
            )
            Intent.ACTION_SEND_MULTIPLE ->
                IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java)
                    .orEmpty()
                    .filterNotNull()
            else -> emptyList()
        }
        val clip = intent.clipData
        val clipItemCount = clip?.itemCount ?: 0
        val clipOverflow = clipItemCount > MAX_CLIP_ITEMS_SCANNED
        val clipUris = if (clip == null || clipOverflow) {
            emptyList()
        } else {
            buildList {
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i).uri?.let(::add)
                }
            }
        }
        IncomingIntentPolicy.extract(
            action = intent.action,
            hasReadGrantFlag = hasReadGrant,
            extraProcessText = intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString(),
            extraText = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(),
            extraStreams = extraStreams,
            clipUris = clipUris,
            clipOverflow = clipOverflow,
            clipItemCount = clipItemCount,
        )
    } catch (e: RuntimeException) {
        Log.w(TAG, "malformed incoming intent", e)
        IncomingIntentPolicy.Result.Empty
    }

    companion object {
        private const val TAG = "IncomingActivity"
        private const val MAX_CLIP_ITEMS_SCANNED = IncomingFiles.MAX_URIS * 4

        /**
         * Tells `MainActivity` the inbox has something. Carries nothing
         * itself: `MainActivity` is exported, and anything in the intent
         * could have been put there by any app.
         */
        const val ACTION_DELIVER = "tech.lolli.toolbox.INCOMING"
    }
}

/** Pure bounded FIFO queue extracted from [IncomingInbox] for JVM unit tests. */
internal class BoundedInboxQueue(
    private val maxPending: Int = MAX_PENDING,
    private val maxStaged: Int = MAX_STAGED,
) {
    data class Entry(val id: Long, val payload: String)

    private val nextId = AtomicLong(1L)
    private val queue = ArrayDeque<Entry>()

    /** Stages [payload] without evicting existing entries until [commit] runs. */
    @Synchronized
    fun stage(payload: String): Long? {
        if (queue.size >= maxPending + maxStaged) return null
        val id = nextId.getAndIncrement()
        queue.addLast(Entry(id, payload))
        return id
    }

    /** Enforces [maxPending] after launch succeeds, returning evicted payloads for async cleanup. */
    @Synchronized
    fun commit(): List<String> {
        val evicted = mutableListOf<String>()
        while (queue.size > maxPending) {
            evicted.add(queue.removeFirst().payload)
        }
        return evicted
    }

    @Synchronized
    fun take(): String? = queue.removeFirstOrNull()?.payload

    @Synchronized
    fun hasPending(): Boolean = queue.isNotEmpty()

    @Synchronized
    fun remove(id: Long): String? {
        val idx = queue.indexOfFirst { it.id == id }
        if (idx < 0) return null
        return queue.removeAt(idx).payload
    }

    companion object {
        const val MAX_PENDING = 16
        const val MAX_STAGED = 8
    }
}

/** Bounded queue of payloads from [IncomingActivity], held until Dart takes them. */
object IncomingInbox {
    private val inbox = BoundedInboxQueue()

    fun stage(payload: String): Long? = inbox.stage(payload)

    fun commit(context: Context, @Suppress("UNUSED_PARAMETER") token: Long) {
        for (old in inbox.commit()) discardAsync(context, old)
    }

    fun take(): String? = inbox.take()

    fun hasPending(): Boolean = inbox.hasPending()

    fun rollback(context: Context, token: Long) {
        val removed = inbox.remove(token) ?: return
        discardAsync(context, removed)
    }

    private fun discardAsync(context: Context, payload: String) {
        val paths = runCatching {
            val arr = JSONObject(payload).optJSONArray("paths") ?: return@runCatching emptyList()
            (0 until arr.length()).mapNotNull { arr.optString(it).takeIf(String::isNotBlank) }
        }.getOrDefault(emptyList())
        IncomingFiles.discardPathsAsync(context, paths)
    }
}
