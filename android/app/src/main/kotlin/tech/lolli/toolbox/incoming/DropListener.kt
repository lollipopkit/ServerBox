package tech.lolli.toolbox.incoming

import android.app.Activity
import android.net.Uri
import android.util.Log
import android.view.DragAndDropPermissions
import android.view.DragEvent
import android.view.View
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/** Tracks drag generations and drops so `exited` never races `performOperation` or newer drags. */
internal class DragExitTracker {
    private var generation = 0L
    private var droppedThisDrag = false

    @Synchronized
    fun onDragStarted(): Long {
        generation++
        droppedThisDrag = false
        return generation
    }

    @Synchronized
    fun onDropAccepted(): Long {
        droppedThisDrag = true
        return generation
    }

    @Synchronized
    fun onDragEnded(eventResult: Boolean): Boolean {
        val shouldExit = !droppedThisDrag || !eventResult
        droppedThisDrag = false
        return shouldExit
    }

    @Synchronized
    fun isCurrent(dragGeneration: Long): Boolean = generation == dragGeneration
}

/**
 * Files dropped onto the app from another window (desktop mode, split screen).
 *
 * Replaces `desktop_drop`'s own listener, which releases the drop's read grant
 * before anything has read the files and hands Dart `content://` URIs where it
 * expects paths. This keeps the grant until the files are copied in
 * ([IncomingFiles]) and answers on the plugin's channel with paths, so its
 * `DropTarget` widgets work unchanged.
 *
 * TODO: remove once desktop_drop reads the files before releasing the grant.
 */
class DropListener(
    private val activity: Activity,
    messenger: BinaryMessenger,
    /** Asks Dart whether a drop target is under the drop (`DropZones`). */
    private val accepts: (answer: (Boolean) -> Unit) -> Unit,
    /** Asks Dart whether any drop target actually claimed [paths] during `performOperation`. */
    private val confirmConsumed: (paths: List<String>, answer: (Boolean) -> Unit) -> Unit,
    private val onFailed: (Throwable) -> Unit,
) : View.OnDragListener {
    /** `desktop_drop`'s channel: `entered`/`updated` [x, y] in px, `exited`, `performOperation` [paths]. */
    private val channel = MethodChannel(messenger, "desktop_drop")
    private val exitTracker = DragExitTracker()
    private val destroyed = AtomicBoolean(false)

    fun dispose() {
        destroyed.set(true)
    }

    override fun onDrag(view: View, event: DragEvent): Boolean {
        when (event.action) {
            DragEvent.ACTION_DRAG_STARTED -> {
                exitTracker.onDragStarted()
                val desc = event.clipDescription
                return desc != null && desc.mimeTypeCount > 0
            }
            DragEvent.ACTION_DRAG_ENTERED -> invokeChannel("entered", listOf(event.x.toDouble(), event.y.toDouble()))
            DragEvent.ACTION_DRAG_LOCATION -> invokeChannel("updated", listOf(event.x.toDouble(), event.y.toDouble()))
            DragEvent.ACTION_DRAG_EXITED -> invokeChannel("exited", null)
            DragEvent.ACTION_DRAG_ENDED -> {
                if (exitTracker.onDragEnded(event.result)) {
                    invokeChannel("exited", null)
                }
            }
            DragEvent.ACTION_DROP -> return drop(event)
        }
        return true
    }

    private fun drop(event: DragEvent): Boolean {
        val clip = event.clipData
        val uris = LinkedHashSet<Uri>()
        for (i in 0 until (clip?.itemCount ?: 0)) {
            clip?.getItemAt(i)?.uri?.let { uris.add(it) }
            if (uris.size > IncomingFiles.MAX_URIS) {
                invokeChannel("exited", null)
                onFailed(SecurityException("too many dropped files"))
                return false
            }
        }
        if (uris.isEmpty()) {
            invokeChannel("exited", null)
            return false
        }
        // Taken now: the grant can only be asked for while the event is live.
        val grant = activity.requestDragAndDropPermissions(event)
        if (grant == null) {
            invokeChannel("exited", null)
            onFailed(SecurityException("drag-and-drop read grant denied"))
            return false
        }
        val uriList = uris.toList()
        val dragGeneration = exitTracker.onDropAccepted()
        // Nothing is copied for a drop that lands where no target takes it.
        try {
            accepts { yes ->
                if (yes && isAlive()) {
                    copy(uriList, grant, dragGeneration)
                } else {
                    releaseQuietly(grant)
                    exitIfCurrent(dragGeneration)
                }
            }
        } catch (e: RuntimeException) {
            releaseQuietly(grant)
            exitIfCurrent(dragGeneration)
            onFailed(e)
            return false
        }
        return true
    }

    private fun copy(uris: List<Uri>, grant: DragAndDropPermissions, dragGeneration: Long) {
        val appContext = activity.applicationContext
        try {
            IncomingFiles.copyAsync(
                context = appContext,
                executor = IncomingFiles.dropExecutor,
                uris = uris,
                isCancelled = { destroyed.get() },
                maxDurationMs = IncomingFiles.DROP_COPY_TIMEOUT_MS,
                onFinally = { releaseQuietly(grant) },
                onComplete = { result ->
                    activity.runOnUiThread {
                        if (!isAlive()) {
                            result.getOrNull()?.let { IncomingFiles.discardBatchAsync(appContext, it.dir) }
                            return@runOnUiThread
                        }
                        result.fold(
                            onSuccess = { batch -> deliverBatch(appContext, batch, dragGeneration) },
                            onFailure = {
                                Log.w(TAG, "copy failed", it)
                                exitIfCurrent(dragGeneration)
                                onFailed(it)
                            },
                        )
                    }
                },
            )
        } catch (e: RejectedExecutionException) {
            Log.w(TAG, "copy executor full", e)
            exitIfCurrent(dragGeneration)
            onFailed(e)
        }
    }

    private fun deliverBatch(
        appContext: android.content.Context,
        batch: IncomingFiles.Batch,
        dragGeneration: Long,
    ) {
        // Never deliver a stale drop's copy into a newer drag's target.
        if (!exitTracker.isCurrent(dragGeneration)) {
            IncomingFiles.discardBatchAsync(appContext, batch.dir)
            return
        }
        try {
            channel.invokeMethod(
                "performOperation",
                batch.paths,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        // `desktop_drop` catches errors and returns null even when no target accepted.
                        try {
                            confirmConsumed(batch.paths) { consumed ->
                                if (!consumed) {
                                    IncomingFiles.discardBatchAsync(appContext, batch.dir)
                                }
                            }
                        } catch (e: RuntimeException) {
                            Log.w(TAG, "confirmConsumed failed", e)
                            IncomingFiles.discardBatchAsync(appContext, batch.dir)
                        }
                    }
                    override fun error(code: String, message: String?, details: Any?) {
                        Log.w(TAG, "performOperation error $code: $message")
                        IncomingFiles.discardBatchAsync(appContext, batch.dir)
                    }
                    override fun notImplemented() {
                        IncomingFiles.discardBatchAsync(appContext, batch.dir)
                    }
                },
            )
        } catch (e: RuntimeException) {
            Log.w(TAG, "performOperation failed", e)
            IncomingFiles.discardBatchAsync(appContext, batch.dir)
            exitIfCurrent(dragGeneration)
            onFailed(e)
        }
    }

    private fun exitIfCurrent(dragGeneration: Long) {
        if (exitTracker.isCurrent(dragGeneration)) {
            invokeChannel("exited", null)
        }
    }

    private fun isAlive(): Boolean = !destroyed.get() && !activity.isFinishing && !activity.isDestroyed

    private fun invokeChannel(method: String, arguments: Any?) {
        try {
            channel.invokeMethod(method, arguments)
        } catch (e: RuntimeException) {
            Log.w(TAG, "channel call $method failed", e)
        }
    }

    private fun releaseQuietly(grant: DragAndDropPermissions) {
        try {
            grant.release()
        } catch (e: RuntimeException) {
            Log.w(TAG, "grant release failed", e)
        }
    }

    private companion object {
        const val TAG = "DropListener"
    }
}
