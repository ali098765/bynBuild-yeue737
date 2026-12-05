package com.example.alad_pro

import android.app.Activity
import android.content.pm.ServiceInfo
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.media.MediaRecorder
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private val methodName = "alad.pro/system_audio"
    private val eventName = "alad.pro/system_audio_events"
    private val requestCode = 7741
    private var pendingStart: MethodChannel.Result? = null
    private var projection: MediaProjection? = null
    private var recorder: AudioRecord? = null
    private var captureThread: Thread? = null
    private var eventSink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile private var capturing = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodName).setMethodCallHandler { call, result ->
            when (call.method) {
                "startCapture" -> startCapture(result)
                "stopCapture" -> { stopCapture(); result.success(null) }
                "hasOverlayPermission" -> result.success(Build.VERSION.SDK_INT < Build.VERSION_CODES.M || android.provider.Settings.canDrawOverlays(this))
                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !android.provider.Settings.canDrawOverlays(this)) {
                        startActivity(Intent(android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION, android.net.Uri.parse("package:$packageName")))
                    }
                    result.success(null)
                }
                "showOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_SHOW, call.argument<String>("text"), call.argument<String>("stats")); result.success(null) }
                "updateOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_UPDATE, call.argument<String>("text"), call.argument<String>("stats")); result.success(null) }
                "hideOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_HIDE, null, null); result.success(null) }
                else -> result.notImplemented()
            }
        }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventName).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { eventSink = events }
            override fun onCancel(arguments: Any?) { eventSink = null }
        })
    }

    private fun sendOverlay(action: String, text: String?, stats: String?) {
        val intent = Intent(this, TranslationOverlayService::class.java).apply {
            this.action = action
            if (text != null) putExtra(TranslationOverlayService.EXTRA_TEXT, text)
            if (stats != null) putExtra(TranslationOverlayService.EXTRA_STATS, stats)
        }
        try { startService(intent) } catch (_: Exception) {}
    }

    private fun startCapture(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.error("UNSUPPORTED", "التقاط صوت التطبيقات يحتاج Android 10 أو أحدث.", null)
            return
        }
        if (capturing) { result.success(true); return }
        pendingStart = result
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 7742)
            return
        }
        launchProjectionConsent()
    }

    private fun launchProjectionConsent() {
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        @Suppress("DEPRECATION")
        startActivityForResult(manager.createScreenCaptureIntent(), requestCode)
    }

    @Deprecated("Deprecated in Android API, retained for FlutterActivity compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != this.requestCode) return
        val result = pendingStart
        pendingStart = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result?.success(false)
            return
        }
        try {
            // Android 14+ requires the mediaProjection foreground service to be
            // running before getMediaProjection() is called.
            val serviceIntent = Intent(this, ProjectionForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
            mainHandler.postDelayed({
                try {
                    val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                    projection = manager.getMediaProjection(resultCode, data)
                    beginRecording()
                    result?.success(true)
                } catch (e: Exception) {
                    stopCapture()
                    result?.error("CAPTURE_FAILED", e.message, null)
                }
            }, 350)
        } catch (e: Exception) {
            stopCapture()
            result?.error("CAPTURE_FAILED", e.message, null)
        }
    }

    @Deprecated("Deprecated in Android API, retained for FlutterActivity compatibility")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 7742) {
            if (grantResults.isNotEmpty() && grantResults[0] == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                launchProjectionConsent()
            } else {
                pendingStart?.error("PERMISSION_DENIED", "أندرويد يتطلب إذن الصوت لتفعيل Audio Playback Capture. التطبيق يلتقط تشغيل التطبيقات ولا يسجل صوت الميكروفون.", null)
                pendingStart = null
            }
        }
    }

    private fun beginRecording() {
        val mediaProjection = projection ?: throw IllegalStateException("MediaProjection unavailable")
        val config = AudioPlaybackCaptureConfiguration.Builder(mediaProjection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(16000)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()
        val minBuffer = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val bufferSize = maxOf(minBuffer, 8192)
        val audioRecord = AudioRecord.Builder()
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferSize)
            .setAudioPlaybackCaptureConfig(config)
            .build()
        if (audioRecord.state != AudioRecord.STATE_INITIALIZED) {
            audioRecord.release()
            throw IllegalStateException("تعذر تهيئة مسجل صوت النظام")
        }
        recorder = audioRecord
        capturing = true
        audioRecord.startRecording()
        captureThread = thread(name = "ALAD-System-Audio") {
            val readBuffer = ByteArray(4096)
            val chunk = ByteArrayOutputStream()
            val chunkBytes = 16000 * 2 * 5
            while (capturing) {
                val count = audioRecord.read(readBuffer, 0, readBuffer.size)
                if (count > 0) {
                    chunk.write(readBuffer, 0, count)
                    if (chunk.size() >= chunkBytes) {
                        val bytes = chunk.toByteArray()
                        chunk.reset()
                        mainHandler.post { eventSink?.success(bytes) }
                    }
                } else if (count < 0) {
                    mainHandler.post { eventSink?.error("READ_ERROR", "تعذر قراءة صوت النظام: $count", null) }
                    break
                }
            }
        }
    }

    private fun stopCapture() {
        capturing = false
        try { recorder?.stop() } catch (_: Exception) {}
        try { recorder?.release() } catch (_: Exception) {}
        recorder = null
        try { projection?.stop() } catch (_: Exception) {}
        projection = null
        captureThread = null
        try {
            stopService(Intent(this, ProjectionForegroundService::class.java))
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        stopCapture()
        super.onDestroy()
    }
}
