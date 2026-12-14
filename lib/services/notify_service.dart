import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'i18n.dart';
import 'storage_service.dart';

/// Avisos de los terminales: cuando una sesión pide atención (campanita BEL,
/// OSC 9 o OSC 777;notify, p. ej. Claude Code al terminar o al preguntar) y
/// no la estás mirando, salta una notificación de Android. Tocarla vuelve a
/// esa pestaña. Las notificaciones las pinta MainActivity.kt (sin librerías).
class NotifyService {
  static const _ch = MethodChannel('hssh/secure');

  /// Lo pone TabsHub: abrir la pestaña con ese id
  static void Function(String tabId)? onOpenTab;

  static bool enabled = true; // ajuste «Avisos del terminal»

  static Future<void> init() async {
    enabled = await StorageService.getTermAlerts();
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'openTab' && call.arguments is String) {
        onOpenTab?.call(call.arguments as String);
      }
    });
  }

  static bool get appInForeground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  static final _last = <String, DateTime>{};
  static int _nextId = 5000;
  static final _ids = <String, int>{};

  /// [tabId] identifica la pestaña (una notificación por pestaña, se
  /// reemplaza). Como mucho un aviso cada 10 s por pestaña.
  static Future<void> notify(String tabId, String title, String body) async {
    if (!enabled) return;
    final now = DateTime.now();
    final prev = _last[tabId];
    if (prev != null && now.difference(prev) < const Duration(seconds: 10)) {
      return;
    }
    _last[tabId] = now;
    final id = _ids.putIfAbsent(tabId, () => _nextId++);
    try {
      await _ch.invokeMethod('notify', {
        'id': id,
        'title': title,
        'body': body,
        'tab': tabId,
        'channelName': tr('Terminal alerts'),
      });
    } catch (_) {}
  }

  /// Al volver a mirar la pestaña, el aviso sobra
  static Future<void> clear(String tabId) async {
    final id = _ids[tabId];
    if (id == null) return;
    try {
      await _ch.invokeMethod('cancelNotify', id);
    } catch (_) {}
  }
}
