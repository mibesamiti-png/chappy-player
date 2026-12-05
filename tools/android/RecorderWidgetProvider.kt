package dev.chappy.chappy_player

import android.app.Activity
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Color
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
    val settingsIcon: Int = 0, val recorderIcon: Int = 0, val background: Int = 0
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
                p.getInt("${id}_background", 0).coerceIn(backgrounds.indices))
        }
        fun remove(context: Context, ids: IntArray) {
            val edit = prefs(context).edit()
            for (id in ids) edit.remove("${id}_settings").remove("${id}_recorder")
                .remove("${id}_background")
            edit.apply()
        }
    }
    fun save(context: Context, id: Int) {
        prefs(context).edit()
            .putInt("${id}_settings", settingsIcon.coerceIn(settingsIcons.indices))
            .putInt("${id}_recorder", recorderIcon.coerceIn(recorderIcons.indices))
            .putInt("${id}_background", background.coerceIn(backgrounds.indices))
            .apply()
    }
    fun render(context: Context): RemoteViews =
        RemoteViews(context.packageName, R.layout.chappy_recorder_widget).apply {
            setTextViewCompoundDrawables(R.id.recorder_widget_settings, 0,
                settingsIcons[settingsIcon.coerceIn(settingsIcons.indices)], 0, 0)
            setTextViewCompoundDrawables(R.id.recorder_widget_open, 0,
                recorderIcons[recorderIcon.coerceIn(recorderIcons.indices)], 0, 0)
            setInt(R.id.recorder_widget_root, "setBackgroundColor",
                backgrounds[background.coerceIn(backgrounds.indices)])
        }
}

/** A visible camera-recorder launcher; never requests or starts capture. */
class RecorderWidgetProvider : AppWidgetProvider() {
    companion object {
        const val ACTION_OPEN = "dev.chappy.chappy_player.OPEN_RECORDER"
        const val ACTION_SETTINGS = "dev.chappy.chappy_player.OPEN_RECORDER_SETTINGS"
        fun destination(intent: Intent?): String? = when (intent?.action) {
            ACTION_OPEN -> "open"
            ACTION_SETTINGS -> "settings"
            else -> null
        }
        internal fun updateOne(context: Context, manager: AppWidgetManager, id: Int) {
            val views = RecorderWidgetAppearance.load(context, id).render(context)
            for ((button, action) in listOf(
                R.id.recorder_widget_open to ACTION_OPEN,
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
        setContentView(root)
        fun label(value: String) {
            root.addView(TextView(this).apply { text = value; textSize = 16f })
        }
        label("Chappy Recorder ウィジェット")
        label("録画画面・設定の表示は固定。アイコンと背景色を選択できます。")
        val preview = FrameLayout(this)
        root.addView(preview, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(80)))
        val current = RecorderWidgetAppearance.load(this, id)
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
        fun selection() = RecorderWidgetAppearance(settings.selectedItemPosition,
            recorder.selectedItemPosition, background.selectedItemPosition)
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
        for (spinner in listOf(settings, recorder, background)) spinner.onItemSelectedListener = listener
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
