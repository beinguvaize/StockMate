package com.ledgr.mobile_app

import android.app.ActivityManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterFragmentActivity
import java.lang.ref.WeakReference

// local_auth (fingerprint unlock) needs a FragmentActivity.
class MainActivity : FlutterFragmentActivity() {
    companion object {
        // The one screen of this process that runs the app.
        private var running = WeakReference<MainActivity>(null)
        private const val WAS_SECOND = "secondCopy"
    }

    private var secondCopy = false
    private var inFront = false
    private var afterDestroy: (() -> Unit)? = null
    private val handler = Handler(Looper.getMainLooper())

    // A second copy runs nothing: not the app, so no second bill queue.
    override fun getDartEntrypointFunctionName(): String =
        if (secondCopy) "secondCopy" else super.getDartEntrypointFunctionName()

    // A link, then the old card in recent apps, used to give two live copies,
    // both with the bill queue. The second one runs an empty entry point
    // (main.dart) and the older one, which may hold an open bill, stays. It
    // closes only once the older one has really come forward. If the older one
    // cannot (it sits in another app's task, under that app's screen), the
    // older one closes and this one starts the app after it is gone.
    override fun onCreate(savedInstanceState: Bundle?) {
        val older = running.get()?.takeIf { !it.isDestroyed && !it.isFinishing }
        secondCopy = older != null
        // The empty screen's saved state must not come back as the app.
        val fromEmpty = savedInstanceState?.getBoolean(WAS_SECOND) == true
        super.onCreate(if (secondCopy || fromEmpty) null else savedInstanceState)
        if (older == null) {
            running = WeakReference(this)
            return
        }
        val manager = getSystemService(ActivityManager::class.java)
        @Suppress("DEPRECATION")
        val own = manager.appTasks.firstOrNull { it.taskInfo.id == older.taskId }
        if (own != null) {
            // The app's own task: whatever is on it (camera, print) stays.
            own.moveToFront()
            closeFor(older)
            return
        }
        // Another app's task: REORDER_TASKS. Watched, as it may not be on top there.
        manager.moveTaskToFront(older.taskId, 0)
        // Up to 5 s: a slow phone must not lose an open bill.
        waitFor(older, 50)
    }

    private fun waitFor(older: MainActivity, tries: Int) {
        handler.postDelayed({
            when {
                older.inFront -> closeFor(older)
                tries > 0 && !older.isDestroyed -> waitFor(older, tries - 1)
                else -> replace(older)
            }
        }, 100)
    }

    private fun closeFor(older: MainActivity) {
        if (intent?.data != null) older.onNewIntent(intent)
        if (taskId != older.taskId && isTaskRoot) finishAndRemoveTask() else finish()
    }

    // The older one gives way. This one comes back to the front and is made
    // again, with the app, only after the older engine has gone.
    private fun replace(older: MainActivity) {
        @Suppress("DEPRECATION")
        getSystemService(ActivityManager::class.java).appTasks
            .firstOrNull { it.taskInfo.id == taskId }?.moveToFront()
        if (older.isDestroyed) return recreate()
        older.afterDestroy = { if (!isDestroyed) recreate() }
        older.finish()
    }

    override fun onPostResume() {
        super.onPostResume()
        inFront = true
    }

    override fun onPause() {
        inFront = false
        super.onPause()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        if (secondCopy) outState.putBoolean(WAS_SECOND, true)
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        if (running.get() === this) running.clear()
        super.onDestroy()
        afterDestroy?.invoke()
        afterDestroy = null
    }
}
