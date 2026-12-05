package com.example.alad_pro

import android.app.Service
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.IBinder
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

class TranslationOverlayService : Service() {
    private lateinit var wm: WindowManager
    private var root: LinearLayout? = null
    private var translationView: TextView? = null
    private var statsView: TextView? = null
    private var collapsed = false
    private var latestText = "بانتظار الترجمة…"
    private var latestStats = "00:00  •  0 مقطع"
    private lateinit var params: WindowManager.LayoutParams

    override fun onCreate() { super.onCreate(); wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_HIDE -> { removeOverlay(); stopSelf(); return START_NOT_STICKY }
            ACTION_UPDATE -> {
                latestText = intent.getStringExtra(EXTRA_TEXT) ?: latestText
                latestStats = intent.getStringExtra(EXTRA_STATS) ?: latestStats
                if (root == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && android.provider.Settings.canDrawOverlays(this)) showOverlay()
                updateViews()
            }
            ACTION_SHOW -> {
                latestText = intent.getStringExtra(EXTRA_TEXT) ?: latestText
                latestStats = intent.getStringExtra(EXTRA_STATS) ?: latestStats
                showOverlay()
            }
        }
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    private fun showOverlay() {
        if (root != null) { updateViews(); return }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !android.provider.Settings.canDrawOverlays(this)) { stopSelf(); return }
        val bg = GradientDrawable().apply { setColor(Color.rgb(22, 32, 49)); cornerRadius = dp(18).toFloat(); setStroke(dp(1), Color.rgb(54, 214, 195)) }
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; background = bg; setPadding(dp(13), dp(10), dp(13), dp(12)); elevation = dp(12).toFloat() }
        val header = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        val title = TextView(this).apply { text = "ALAD PRO  •  ترجمة مباشرة"; setTextColor(Color.rgb(54,214,195)); textSize = 14f; typeface = Typeface.DEFAULT_BOLD }
        header.addView(title, LinearLayout.LayoutParams(0, dp(38), 1f))
        header.addView(Button(this).apply { text = "−"; minWidth = dp(38); setOnClickListener { collapsed = !collapsed; updateViews() } })
        header.addView(Button(this).apply { text = "×"; minWidth = dp(38); setOnClickListener { removeOverlay(); stopSelf() } })
        box.addView(header)
        statsView = TextView(this).apply { setTextColor(Color.LTGRAY); textSize = 11f; setPadding(0, dp(3), 0, dp(8)) }
        box.addView(statsView)
        translationView = TextView(this).apply { setTextColor(Color.WHITE); textSize = 17f; setLineSpacing(dp(3).toFloat(), 1f); maxLines = 8 }
        box.addView(translationView)
        box.addView(Button(this).apply { text = "نسخ الترجمة"; setOnClickListener { val cb = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager; cb.setPrimaryClip(ClipData.newPlainText("ALAD translation", latestText)) } })
        box.setOnTouchListener(object : View.OnTouchListener {
            var sx=0; var sy=0; var tx=0f; var ty=0f
            override fun onTouch(v: View, e: MotionEvent): Boolean {
                when (e.action) {
                    MotionEvent.ACTION_DOWN -> { sx=params.x; sy=params.y; tx=e.rawX; ty=e.rawY; return true }
                    MotionEvent.ACTION_MOVE -> { params.x=sx+(e.rawX-tx).toInt(); params.y=sy+(e.rawY-ty).toInt(); try { wm.updateViewLayout(box, params) } catch (_: Exception) {}; return true }
                }
                return false
            }
        })
        params = WindowManager.LayoutParams(dp(330), WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY else WindowManager.LayoutParams.TYPE_PHONE,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN, PixelFormat.TRANSLUCENT)
            .apply { gravity = Gravity.TOP or Gravity.START; x=dp(12); y=dp(140) }
        root = box
        try { wm.addView(box, params); updateViews() } catch (_: Exception) { root=null; stopSelf() }
    }

    private fun updateViews() {
        statsView?.text = latestStats
        translationView?.text = latestText
        translationView?.visibility = if (collapsed) View.GONE else View.VISIBLE
        root?.let { if (it.childCount > 3) it.getChildAt(3).visibility = if (collapsed) View.GONE else View.VISIBLE }
    }
    private fun removeOverlay() { try { root?.let { wm.removeView(it) } } catch (_: Exception) {}; root=null; translationView=null; statsView=null }
    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    override fun onDestroy() { removeOverlay(); super.onDestroy() }
    override fun onBind(intent: Intent?): IBinder? = null
    companion object {
        const val ACTION_SHOW="com.example.alad_pro.overlay.SHOW"
        const val ACTION_UPDATE="com.example.alad_pro.overlay.UPDATE"
        const val ACTION_HIDE="com.example.alad_pro.overlay.HIDE"
        const val EXTRA_TEXT="translation"
        const val EXTRA_STATS="stats"
    }
}
