package dev.chappy.chappy_player

import android.app.Activity
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Base64
import java.io.ByteArrayOutputStream
import android.widget.Toast
import android.widget.ScrollView
import android.os.Bundle
import android.view.View
import android.widget.AdapterView
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.RemoteViews
import android.widget.Spinner
import android.widget.TextView

/** Appearance only. Fixed, visible recorder labels and actions are not editable. */
internal data class RecorderWidgetAppearance(
    val settingsIcon: Int = 0, val recorderIcon: Int = 0, val background: Int = 0,
    val settingsArtwork: String? = null, val recorderArtwork: String? = null,
    val screenOffDestination: Boolean = false
) {
    companion object {
        val settingsIcons = intArrayOf(
            android.R.drawable.ic_menu_preferences, android.R.drawable.ic_menu_manage)
        val recorderIcons = intArrayOf(
            android.R.drawable.ic_menu_camera, android.R.drawable.presence_video_online)
        val backgrounds = intArrayOf(Color.rgb(38, 50, 56), Color.rgb(28, 39, 65),
            Color.rgb(45, 45, 45), Color.rgb(35, 60, 45))
        private fun prefs(context: Context) =
            context.getSharedPreferences("recorder_widget_appearance_v1", Context.MODE_PRIVATE)
        fun load(context: Context, id: Int): RecorderWidgetAppearance {
            val p = prefs(context)
            return RecorderWidgetAppearance(
                p.getInt("${id}_settings", 0).coerceIn(settingsIcons.indices),
                p.getInt("${id}_recorder", 0).coerceIn(recorderIcons.indices),
                p.getInt("${id}_background", 0).coerceIn(backgrounds.indices),
                p.getString("${id}_settings_art", null), p.getString("${id}_recorder_art", null),
                p.getBoolean("${id}_screen_off_destination", false))
        }
        fun remove(context: Context, ids: IntArray) {
            val edit = prefs(context).edit()
            for (id in ids) edit.remove("${id}_settings").remove("${id}_recorder")
                .remove("${id}_background").remove("${id}_settings_art")
                .remove("${id}_recorder_art").remove("${id}_screen_off_destination")
            edit.apply()
        }
    }
    fun save(context: Context, id: Int) {
        prefs(context).edit()
            .putInt("${id}_settings", settingsIcon.coerceIn(settingsIcons.indices))
            .putInt("${id}_recorder", recorderIcon.coerceIn(recorderIcons.indices))
            .putInt("${id}_background", background.coerceIn(backgrounds.indices))
            .putString("${id}_settings_art", settingsArtwork)
            .putString("${id}_recorder_art", recorderArtwork)
            .putBoolean("${id}_screen_off_destination", screenOffDestination)
            .apply()
    }
    fun render(context: Context): RemoteViews =
        RemoteViews(context.packageName, R.layout.chappy_recorder_widget).apply {
            fun artwork(view: Int, encoded: String?, fallback: Int) {
                val bitmap = try {
                    if (encoded == null || encoded.length > 131072) null else {
                        val bytes = Base64.decode(encoded, Base64.NO_WRAP)
                        BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                    }
                } catch (_: Exception) { null }
                if (bitmap != null) setImageViewBitmap(view, bitmap)
                else setImageViewResource(view, fallback)
            }
            artwork(R.id.recorder_widget_settings_art, settingsArtwork,
                settingsIcons[settingsIcon.coerceIn(settingsIcons.indices)])
            artwork(R.id.recorder_widget_open_art, recorderArtwork,
                recorderIcons[recorderIcon.coerceIn(recorderIcons.indices)])
            setInt(R.id.recorder_widget_root, "setBackgroundColor",
                backgrounds[background.coerceIn(backgrounds.indices)])
        }
}

/** A visible camera-recorder launcher; never requests or starts capture. */
class RecorderWidgetProvider : AppWidgetProvider() {
    companion object {
        const val ACTION_OPEN = "dev.chappy.chappy_player.OPEN_RECORDER"
        const val ACTION_SCREEN_OFF = "dev.chappy.chappy_player.OPEN_SCREEN_OFF_OPTIONS"
        const val ACTION_SETTINGS = "dev.chappy.chappy_player.OPEN_RECORDER_SETTINGS"
        fun destination(intent: Intent?): String? = when (intent?.action) {
            ACTION_OPEN -> "open"
            ACTION_SCREEN_OFF -> "screenOff"
            ACTION_SETTINGS -> "settings"
            else -> null
        }
        internal fun updateOne(context: Context, manager: AppWidgetManager, id: Int) {
            val appearance = RecorderWidgetAppearance.load(context, id)
            val views = appearance.render(context)
            for ((button, action) in listOf(
                R.id.recorder_widget_open to (if (appearance.screenOffDestination) ACTION_SCREEN_OFF else ACTION_OPEN),
                R.id.recorder_widget_settings to ACTION_SETTINGS
            )) {
                val intent = Intent(context, MainActivity::class.java).apply {
                    this.action = action
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                }
                views.setOnClickPendingIntent(button, PendingIntent.getActivity(
                    context, id, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
            }
            manager.updateAppWidget(id, views)
        }
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        for (id in ids) updateOne(context, manager, id)
    }
    override fun onDeleted(context: Context, ids: IntArray) {
        RecorderWidgetAppearance.remove(context, ids)
        super.onDeleted(context, ids)
    }
}

/** Launcher configuration: only the appearance of this existing widget. */
class RecorderWidgetAppearanceActivity : Activity() {
    private var settingsArt: String? = null
    private var recorderArt: String? = null
    private var previewUpdate: (() -> Unit)? = null

    private fun pickArtwork(request: Int) {
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
            }, request)
        } catch (_: Exception) {
            Toast.makeText(this, "画像選択を開けません", Toast.LENGTH_SHORT).show()
        }
    }

    @Deprecated("Activity result callback for platform document picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode !in 101..102 || resultCode != RESULT_OK) return
        val uri = data?.data ?: return
        try {
            val bytes = contentResolver.openInputStream(uri)?.use { stream ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    require(output.size() + count <= 2 * 1024 * 1024)
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            } ?: error("No image")
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            require(bounds.outWidth in 1..8192 && bounds.outHeight in 1..8192)
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / sample > 256) sample *= 2
            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size,
                BitmapFactory.Options().apply { inSampleSize = sample }) ?: error("Invalid image")
            val ratio = 64f / maxOf(bitmap.width, bitmap.height)
            val scaled = Bitmap.createScaledBitmap(bitmap,
                maxOf(1, (bitmap.width * ratio).toInt()), maxOf(1, (bitmap.height * ratio).toInt()), true)
            val output = ByteArrayOutputStream()
            check(scaled.compress(Bitmap.CompressFormat.PNG, 100, output))
            val encoded = Base64.encodeToString(output.toByteArray(), Base64.NO_WRAP)
            require(encoded.length <= 131072)
            if (requestCode == 101) settingsArt = encoded else recorderArt = encoded
            previewUpdate?.invoke()
        } catch (_: Exception) {
            Toast.makeText(this, "画像を読み込めません（2MB以内の対応画像）", Toast.LENGTH_LONG).show()
        }
    }
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID,
            AppWidgetManager.INVALID_APPWIDGET_ID)
        val response = Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
        setResult(RESULT_CANCELED, response)
        val manager = AppWidgetManager.getInstance(this)
        val ownProvider = ComponentName(this, RecorderWidgetProvider::class.java)
        if (id == AppWidgetManager.INVALID_APPWIDGET_ID ||
            manager.getAppWidgetInfo(id)?.provider != ownProvider) {
            finish()
            return
        }
        title = "Chappy Recorder — 外観設定"
        val density = resources.displayMetrics.density
        fun dp(n: Int) = (n * density + 0.5f).toInt()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(16), dp(20), dp(16))
        }
        setContentView(ScrollView(this).apply { addView(root) })
        fun label(value: String) {
            root.addView(TextView(this).apply { text = value; textSize = 16f })
        }
        label("Chappy Recorder ウィジェット")
        label("録画画面・設定の表示とカメラマークは固定。画像と背景色を選択できます。")
        val preview = FrameLayout(this)
        root.addView(preview, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(80)))
        val current = RecorderWidgetAppearance.load(this, id)
        settingsArt = current.settingsArtwork
        recorderArt = current.recorderArtwork
        fun selector(name: String, values: List<String>, selected: Int): Spinner {
            label(name)
            return Spinner(this).also { spinner ->
                spinner.adapter = ArrayAdapter(this, android.R.layout.simple_spinner_dropdown_item, values)
                root.addView(spinner)
                spinner.setSelection(selected)
            }
        }
        val settings = selector("設定アイコン", listOf("設定", "工具"), current.settingsIcon)
        val recorder = selector("録画アイコン", listOf("カメラ", "ビデオカメラ"), current.recorderIcon)
        val background = selector("背景色", listOf("ブルーグレー", "ネイビー", "チャコール", "ダークグリーン"), current.background)
        val destination = selector("録画画面の表示先", listOf("通常の録画画面", "画面OFF録画の選択位置"),
            if (current.screenOffDestination) 1 else 0)
        fun selection() = RecorderWidgetAppearance(settings.selectedItemPosition,
            recorder.selectedItemPosition, background.selectedItemPosition,
            settingsArt, recorderArt, destination.selectedItemPosition == 1)
        fun refreshPreview() {
            preview.removeAllViews()
            preview.addView(selection().render(this).apply(this, preview))
        }
        val listener = object : AdapterView.OnItemSelectedListener {
            override fun onItemSelected(parent: AdapterView<*>?, view: View?, position: Int, itemId: Long) {
                refreshPreview()
            }
            override fun onNothingSelected(parent: AdapterView<*>?) = Unit
        }
        for (spinner in listOf(settings, recorder, background, destination)) spinner.onItemSelectedListener = listener
        previewUpdate = { refreshPreview() }
        for ((request, title) in listOf(101 to "設定", 102 to "録画")) {
            root.addView(Button(this).apply {
                text = title + "の画像を選ぶ"
                setOnClickListener { pickArtwork(request) }
            })
            root.addView(Button(this).apply {
                text = title + "の画像を解除"
                setOnClickListener {
                    if (request == 101) settingsArt = null else recorderArt = null
                    refreshPreview()
                }
            })
        }
        refreshPreview()
        root.addView(Button(this).apply {
            text = "保存"
            setOnClickListener {
                if (manager.getAppWidgetInfo(id)?.provider == ownProvider) {
                    selection().save(this@RecorderWidgetAppearanceActivity, id)
                    RecorderWidgetProvider.updateOne(this@RecorderWidgetAppearanceActivity, manager, id)
                    setResult(RESULT_OK, response)
                }
                finish()
            }
        })
        root.addView(Button(this).apply {
            text = "キャンセル"
            setOnClickListener { finish() }
        })
    }
}
