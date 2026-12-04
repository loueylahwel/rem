package io.github.loueylahwel.sudo

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.widget.Toast
import java.io.File

/// "Send to PC" in Android's Share sheet. Copies what was shared into the
/// app's cache (the sharing app's permission to read it ends with this
/// activity), leaves it in [ShareInbox] and brings Rem to the front, where
/// Dart picks the PC folder and uploads it. Text with no file (a link)
/// goes to the PC's clipboard instead.
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val intent = intent
        val uris = sharedUris(intent)
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        if (uris.isEmpty()) {
            if (!text.isNullOrBlank()) {
                ShareInbox.put(emptyList(), text)
                openRem()
            }
            finish()
            return
        }
        Toast.makeText(this, "Getting it ready for the PC…", Toast.LENGTH_SHORT).show()
        val dir = File(cacheDir, "share")
        Thread {
            dir.deleteRecursively() // the previous share is sent or dropped
            dir.mkdirs()
            val files = mutableListOf<Map<String, Any>>()
            val used = mutableSetOf<String>()
            for ((i, uri) in uris.withIndex()) {
                try {
                    var name = displayName(uri) ?: "shared-${i + 1}"
                    name = name.replace('/', '_').replace('\\', '_')
                    if (!used.add(name)) name = "${i + 1}-$name"
                    val out = File(dir, name)
                    contentResolver.openInputStream(uri)?.use { input ->
                        out.outputStream().use { input.copyTo(it) }
                    } ?: continue
                    files.add(mapOf("path" to out.path, "name" to name,
                        "size" to out.length()))
                } catch (e: Exception) {
                    // unreadable item: send the rest
                }
            }
            runOnUiThread {
                if (files.isEmpty()) {
                    Toast.makeText(this, "Couldn't read that", Toast.LENGTH_LONG).show()
                } else {
                    ShareInbox.put(files, null)
                    openRem()
                }
                finish()
            }
        }.start()
    }

    private fun sharedUris(intent: Intent): List<Uri> {
        val out = mutableListOf<Uri>()
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            val list = if (Build.VERSION.SDK_INT >= 33)
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            list?.let { out.addAll(it) }
        } else if (intent.action == Intent.ACTION_SEND) {
            val uri = if (Build.VERSION.SDK_INT >= 33)
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else @Suppress("DEPRECATION")
                intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            uri?.let { out.add(it) }
        }
        if (out.isEmpty()) {
            val clip = intent.clipData
            if (clip != null) for (i in 0 until clip.itemCount) {
                clip.getItemAt(i).uri?.let { out.add(it) }
            }
        }
        // Only content the sharing app hands over, never this app's own
        // files (a crafted share of file:///data/data/... must not leak them).
        return out.filter { it.scheme == "content" }
    }

    private fun displayName(uri: Uri): String? = try {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
    } catch (e: Exception) {
        null
    }

    /// Like tapping the launcher icon: the running Rem comes to the front
    /// (no second copy of the app), or Rem starts.
    private fun openRem() {
        val launch = packageManager.getLaunchIntentForPackage(packageName) ?: return
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(launch)
    }
}

/// What was shared, waiting for Dart ("rem/share" channel: "take").
object ShareInbox {
    @Volatile private var files: List<Map<String, Any>> = emptyList()
    @Volatile private var text: String? = null
    var onNew: (() -> Unit)? = null

    fun put(newFiles: List<Map<String, Any>>, newText: String?) {
        files = newFiles
        text = newText
        onNew?.invoke()
    }

    fun take(): Map<String, Any?>? {
        if (files.isEmpty() && text == null) return null
        val out = mapOf("files" to files, "text" to text)
        files = emptyList()
        text = null
        return out
    }
}
