package com.dagavi.homelab_ssh

// FlutterFragmentActivity (no FlutterActivity): lo exige local_auth para el
// diálogo biométrico.
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterFragmentActivity() {
    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hssh/secure")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                // «Ocultar en recientes»: FLAG_SECURE tapa la miniatura y
                // bloquea capturas
                "setSecure" -> {
                    val on = call.arguments as? Boolean ?: false
                    runOnUiThread {
                        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    result.success(null)
                }
                // Aviso de un terminal (campanita / OSC 9 / OSC 777)
                "notify" -> {
                    val id = call.argument<Int>("id") ?: 1
                    val title = call.argument<String>("title") ?: "Homelab SSH"
                    val body = call.argument<String>("body") ?: ""
                    val tab = call.argument<String>("tab") ?: ""
                    val chName = call.argument<String>("channelName") ?: "Terminal alerts"
                    notify(id, title, body, tab, chName)
                    result.success(null)
                }
                "cancelNotify" -> {
                    val id = call.arguments as? Int ?: 0
                    (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(id)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun notify(id: Int, title: String, body: String, tab: String, chName: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val chId = "hssh_alerts"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && nm.getNotificationChannel(chId) == null) {
            nm.createNotificationChannel(
                NotificationChannel(chId, chName, NotificationManager.IMPORTANCE_HIGH))
        }
        // Al tocar: volver a la app y a esa pestaña
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra("hssh_tab", tab)
        }
        val pi = PendingIntent.getActivity(this, id, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            android.app.Notification.Builder(this, chId)
        else android.app.Notification.Builder(this)
        val n = b.setSmallIcon(R.drawable.ic_stat_terminal)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(android.app.Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        try { nm.notify(id, n) } catch (_: SecurityException) {}
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val tab = intent.getStringExtra("hssh_tab")
        if (!tab.isNullOrEmpty()) channel?.invokeMethod("openTab", tab)
    }
}
