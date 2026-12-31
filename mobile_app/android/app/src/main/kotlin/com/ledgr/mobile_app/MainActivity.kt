package com.ledgr.mobile_app

import android.app.ActivityManager
import android.os.Bundle
import io.flutter.embedding.android.FlutterFragmentActivity
import java.lang.ref.WeakReference

// local_auth (fingerprint unlock) needs a FragmentActivity.
class MainActivity : FlutterFragmentActivity() {
    companion object {
        // The one screen of this process that runs the app.
        private var running = WeakReference<MainActivity>(null)
    }

    private var secondCopy = false

    // A second copy runs nothing: not the app, so no second bill queue.
    override fun getDartEntrypointFunctionName(): String =
        if (secondCopy) "secondCopy" else super.getDartEntrypointFunctionName()

    // A link, then the old card in recent apps, used to give two live copies,
    // both with the bill queue. The older one stays (it may hold an open bill):
    // it is handed the link and brought forward, and this one closes,
    // running an empty entry point (main.dart) instead of the app.
    override fun onCreate(savedInstanceState: Bundle?) {
        val older = running.get()?.takeIf { !it.isDestroyed && !it.isFinishing }
        secondCopy = older != null
        super.onCreate(if (older == null) savedInstanceState else null)
        if (older == null) {
            running = WeakReference(this)
            return
        }
        if (intent?.data != null) older.onNewIntent(intent)
        val tasks = getSystemService(ActivityManager::class.java).appTasks
        @Suppress("DEPRECATION")
        tasks.firstOrNull { it.taskInfo.id == older.taskId }?.moveToFront()
        if (taskId != older.taskId && isTaskRoot) finishAndRemoveTask() else finish()
    }

    override fun onDestroy() {
        if (running.get() === this) running.clear()
        super.onDestroy()
    }
}
