package app.trove.trove

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Base64
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties

/**
 * The Android half of Trove's platform bridge.
 *
 * Everything here exists because Dart cannot reach it: the Keystore (vault key
 * wrapping), the Wi-Fi multicast lock (UDP discovery is silently dropped
 * without it), the foreground service that keeps sync alive when the app is
 * backgrounded, share-sheet intake, voice recording, and handing decrypted
 * files to other apps.
 */
class MainActivity : FlutterActivity() {

    private val channelName = "app.trove/native"
    private val shareChannelName = "app.trove/share"

    private var shareSink: EventChannel.EventSink? = null
    private var pendingShare: Map<String, Any?>? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var recorder: MediaRecorder? = null
    private var recordingFile: File? = null
    private var recordingStartedAt: Long = 0L

    companion object {
        private const val PREFS = "trove_secrets"
        private const val KEY_ALIAS = "trove_secret_key_v1"
        private const val PERMISSION_REQUEST = 4711
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(messenger, channelName).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "secretsAvailable" -> result.success(true)
                    "secretRead" -> result.success(secretRead(call.argument<String>("key") ?: ""))
                    "secretWrite" -> {
                        secretWrite(call.argument<String>("key") ?: "", call.argument<String>("value") ?: "")
                        result.success(null)
                    }
                    "secretDelete" -> {
                        prefs().edit().remove(call.argument<String>("key") ?: "").apply()
                        result.success(null)
                    }
                    "acquireMulticastLock" -> {
                        acquireMulticastLock()
                        result.success(null)
                    }
                    "startForegroundSync" -> {
                        val intent = Intent(this, SyncService::class.java).apply {
                            putExtra("title", call.argument<String>("title") ?: "Trove")
                            putExtra("body", call.argument<String>("body") ?: "")
                        }
                        ContextCompat.startForegroundService(this, intent)
                        result.success(null)
                    }
                    "stopForegroundSync" -> {
                        stopService(Intent(this, SyncService::class.java))
                        result.success(null)
                    }
                    "notify" -> {
                        SyncService.notify(
                            this,
                            call.argument<Int>("id") ?: 1,
                            call.argument<String>("title") ?: "Trove",
                            call.argument<String>("body") ?: "",
                        )
                        result.success(null)
                    }
                    "ensureNotificationPermission" -> ensureNotificationPermission(result)
                    "takePendingShare" -> {
                        val share = pendingShare
                        pendingShare = null
                        result.success(share)
                    }
                    "openFile" -> result.success(
                        openFile(call.argument<String>("path") ?: "", call.argument<String>("mime") ?: "*/*")
                    )
                    "startVoiceRecording" -> result.success(startRecording())
                    "stopVoiceRecording" -> {
                        val send = call.argument<Boolean>("send") ?: false
                        result.success(stopRecording(send))
                    }
                    "bringToFront" -> {
                        bringToFront()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("trove_error", e.message ?: e.toString(), null)
            }
        }

        EventChannel(messenger, shareChannelName).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                shareSink = events
                pendingShare?.let {
                    events?.success(it)
                    pendingShare = null
                }
            }

            override fun onCancel(arguments: Any?) {
                shareSink = null
            }
        })

        handleShareIntent(intent)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleShareIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent)
    }

    // ---------------------------------------------------------------- sharing

    private fun handleShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        val mime = intent.type
        val uris = mutableListOf<Uri>()
        if (action == Intent.ACTION_SEND) {
            @Suppress("DEPRECATION")
            val single = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            if (single != null) uris.add(single)
        } else {
            @Suppress("DEPRECATION")
            val many = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            if (many != null) uris.addAll(many)
        }

        val files = uris.mapNotNull { copySharedUri(it) }
        if (text.isNullOrBlank() && files.isEmpty()) return

        val payload = mapOf(
            "text" to text,
            "files" to files,
            "mime" to mime,
            "intentId" to System.currentTimeMillis().toString(),
        )
        // The Flutter side may not be listening yet during a cold start, so the
        // payload is held until it asks for it.
        val sink = shareSink
        if (sink != null) sink.success(payload) else pendingShare = payload
    }

    /** Copy a content:// URI into our own cache, because the grant is temporary. */
    private fun copySharedUri(uri: Uri): String? {
        return try {
            val name = displayName(uri)
            val dir = File(cacheDir, "shared").apply { mkdirs() }
            val target = File(dir, "${System.currentTimeMillis()}-$name")
            contentResolver.openInputStream(uri)?.use { input ->
                target.outputStream().use { output -> input.copyTo(output, 256 * 1024) }
            } ?: return null
            target.absolutePath
        } catch (e: Exception) {
            null
        }
    }

    private fun displayName(uri: Uri): String {
        var name = "shared-${System.currentTimeMillis()}"
        try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && cursor.moveToFirst()) {
                    val value = cursor.getString(index)
                    if (!value.isNullOrBlank()) name = value
                }
            }
        } catch (_: Exception) {
        }
        return name.replace(Regex("[^A-Za-z0-9._-]"), "_").take(80)
    }

    // ---------------------------------------------------------------- secrets

    private fun prefs() = getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keyStore.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private fun secretWrite(key: String, value: String) {
        if (key.isEmpty()) return
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val blob = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" + Base64.encodeToString(encrypted, Base64.NO_WRAP)
        prefs().edit().putString(key, blob).apply()
    }

    private fun secretRead(key: String): String? {
        val blob = prefs().getString(key, null) ?: return null
        return try {
            val parts = blob.split(":")
            if (parts.size != 2) return null
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                secretKey(),
                GCMParameterSpec(128, Base64.decode(parts[0], Base64.NO_WRAP)),
            )
            String(cipher.doFinal(Base64.decode(parts[1], Base64.NO_WRAP)), Charsets.UTF_8)
        } catch (e: Exception) {
            null
        }
    }

    // -------------------------------------------------------------- networking

    private fun acquireMulticastLock() {
        if (multicastLock?.isHeld == true) return
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val lock = wifi.createMulticastLock("trove-discovery")
            lock.setReferenceCounted(true)
            lock.acquire()
            multicastLock = lock
        } catch (_: Exception) {
        }
    }

    // ------------------------------------------------------------- permissions

    private fun ensureNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PERMISSION_REQUEST) {
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
        }
    }

    // ------------------------------------------------------------------- files

    private fun openFile(path: String, mime: String): Boolean {
        return try {
            val file = File(path)
            if (!file.exists()) return false
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            val view = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, if (mime.isBlank()) "*/*" else mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(Intent.createChooser(view, null))
            true
        } catch (e: Exception) {
            false
        }
    }

    // ------------------------------------------------------------------- voice

    private fun startRecording(): Boolean {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.RECORD_AUDIO), PERMISSION_REQUEST + 1)
            throw IllegalStateException("Microphone permission is required")
        }
        stopRecordingInternal()
        val dir = File(cacheDir, "voice").apply { mkdirs() }
        val file = File(dir, "voice-${System.currentTimeMillis()}.m4a")
        val mediaRecorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(this) else @Suppress("DEPRECATION") MediaRecorder()
        mediaRecorder.apply {
            setAudioSource(MediaRecorder.AudioSource.MIC)
            setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            setAudioEncodingBitRate(96000)
            setAudioSamplingRate(44100)
            setOutputFile(file.absolutePath)
            prepare()
            start()
        }
        recorder = mediaRecorder
        recordingFile = file
        recordingStartedAt = System.currentTimeMillis()
        return true
    }

    private fun stopRecording(send: Boolean): Map<String, Any?>? {
        val file = recordingFile
        val duration = System.currentTimeMillis() - recordingStartedAt
        stopRecordingInternal()
        if (!send || file == null || !file.exists() || duration < 400) {
            file?.delete()
            return null
        }
        return mapOf("path" to file.absolutePath, "durationMs" to duration)
    }

    private fun stopRecordingInternal() {
        try {
            recorder?.stop()
        } catch (_: Exception) {
        }
        try {
            recorder?.release()
        } catch (_: Exception) {
        }
        recorder = null
    }

    override fun onPause() {
        super.onPause()
        // Never keep the microphone open while the app is not in front.
        if (recorder != null) stopRecordingInternal()
    }

    // ---------------------------------------------------------------- window

    private fun bringToFront() {
        try {
            val manager = getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            manager.moveTaskToFront(taskId, android.app.ActivityManager.MOVE_TASK_WITH_HOME)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        stopRecordingInternal()
        multicastLock?.let { if (it.isHeld) it.release() }
        multicastLock = null
        super.onDestroy()
    }
}
