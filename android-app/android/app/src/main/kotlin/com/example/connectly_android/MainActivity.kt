package com.example.connectly_android

import android.content.ContentValues
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.OutputStream
import java.util.concurrent.Executors

/**
 * Saves received files into the public Downloads collection
 * (MediaStore.Downloads, e.g. Download/Connectly/<name>) — the same
 * location browser downloads land in — instead of app-private storage.
 *
 * Channel protocol (see _MediaStoreReceiveWriter in lib/main.dart):
 *  begin(displayName, relativePath, mimeType) -> id
 *  write(id, bytes)
 *  finish(id) -> {uri, displayName}
 *  abort(id)
 */
class MainActivity : FlutterActivity() {
    private data class Pending(val uri: Uri, val stream: OutputStream)

    private val pending = mutableMapOf<String, Pending>()
    private var counter = 0
    private val writerExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "connectly/downloads")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "begin" -> {
                        val name = call.argument<String>("displayName")
                        val relative =
                            call.argument<String>("relativePath") ?: "Download/Connectly"
                        val mime =
                            call.argument<String>("mimeType") ?: "application/octet-stream"
                        if (name.isNullOrBlank()) {
                            result.error("BAD_NAME", "displayName is required", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val values = ContentValues().apply {
                                put(MediaStore.Downloads.DISPLAY_NAME, name)
                                put(MediaStore.Downloads.MIME_TYPE, mime)
                                put(MediaStore.Downloads.RELATIVE_PATH, relative)
                                put(MediaStore.Downloads.IS_PENDING, 1)
                            }
                            val uri = contentResolver.insert(
                                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                values,
                            ) ?: throw IllegalStateException("MediaStore insert returned null")
                            val stream = contentResolver.openOutputStream(uri)
                                ?: throw IllegalStateException("Could not open MediaStore output stream")
                            val id = "dl_${counter++}"
                            pending[id] = Pending(uri, stream)
                            result.success(id)
                        } catch (e: Exception) {
                            result.error("BEGIN_FAILED", e.message, null)
                        }
                    }
                    "write" -> {
                        val id = call.argument<String>("id")
                        val bytes = call.argument<ByteArray>("bytes")
                        val entry = id?.let { pending[it] }
                        if (entry == null || bytes == null) {
                            result.error("BAD_WRITE", "Unknown id or missing bytes", null)
                            return@setMethodCallHandler
                        }
                        writerExecutor.execute {
                            try {
                                entry.stream.write(bytes)
                                mainHandler.post { result.success(null) }
                            } catch (e: Exception) {
                                mainHandler.post { result.error("WRITE_FAILED", e.message, null) }
                            }
                        }
                    }
                    "finish" -> {
                        val id = call.argument<String>("id")
                        val entry = id?.let { pending.remove(it) }
                        if (entry == null) {
                            result.error("BAD_FINISH", "Unknown id", null)
                            return@setMethodCallHandler
                        }
                        writerExecutor.execute {
                            try {
                                entry.stream.flush()
                                entry.stream.close()
                                val values = ContentValues().apply {
                                    put(MediaStore.Downloads.IS_PENDING, 0)
                                }
                                contentResolver.update(entry.uri, values, null, null)
                                var displayName = ""
                                contentResolver.query(
                                    entry.uri,
                                    arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                                    null,
                                    null,
                                    null,
                                )?.use { cursor ->
                                    if (cursor.moveToFirst()) {
                                        val idx = cursor.getColumnIndex(
                                            MediaStore.Downloads.DISPLAY_NAME,
                                        )
                                        if (idx >= 0) {
                                            displayName = cursor.getString(idx) ?: ""
                                        }
                                    }
                                }
                                val payload = mapOf(
                                    "uri" to entry.uri.toString(),
                                    "displayName" to displayName,
                                )
                                mainHandler.post { result.success(payload) }
                            } catch (e: Exception) {
                                mainHandler.post { result.error("FINISH_FAILED", e.message, null) }
                            }
                        }
                    }
                    "abort" -> {
                        val id = call.argument<String>("id")
                        val entry = id?.let { pending.remove(it) }
                        if (entry != null) {
                            writerExecutor.execute {
                                try {
                                    entry.stream.close()
                                } catch (_: Exception) {
                                }
                                contentResolver.delete(entry.uri, null, null)
                            }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        writerExecutor.shutdown()
        super.onDestroy()
    }
}
