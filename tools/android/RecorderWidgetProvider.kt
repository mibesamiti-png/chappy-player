package dev.chappy.chappy_player

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews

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
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        for (id in ids) {
            val views = RemoteViews(context.packageName, R.layout.chappy_recorder_widget)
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
}
