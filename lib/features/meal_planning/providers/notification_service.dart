import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest_all.dart' as tz;

/// Aviso de una comida planificada, listo para programar.
class MealReminder {
  const MealReminder({
    required this.id,
    required this.categoryName,
    required this.mealTitle,
    required this.notifyAt,
    required this.minutesBefore,
  });

  final int id;
  final String categoryName;
  final String mealTitle;
  final DateTime notifyAt;
  final int minutesBefore;
}

class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  /// Ícono de la barra de estado (silueta blanca en res/drawable). El plugin
  /// lo busca por nombre: si no existe, initialize y cada zonedSchedule fallan
  /// con invalid_icon y no se programa ningún aviso. Por eso figura también en
  /// res/raw/keep.xml, para que el build release no lo descarte.
  static const _androidIcon = 'ic_stat_notification';

  /// Android admite unas 500 alarmas por app e iOS 64 avisos pendientes:
  /// solo se programan los más próximos.
  static const _maxScheduled = 64;

  static Future<bool>? _initialized;

  /// Idempotente. Devuelve false si el plugin no pudo inicializarse; en ese
  /// caso no se programa nada.
  static Future<bool> initialize() {
    if (kIsWeb) return Future.value(false);
    return _initialized ??= _initialize();
  }

  static Future<bool> _initialize() async {
    try {
      // tz.local queda en UTC a propósito: TZDateTime.from conserva el
      // instante, así que los avisos (de una sola vez) suenan a la hora local
      // correcta sin conocer la zona del dispositivo.
      tz.initializeTimeZones();
      const settings = InitializationSettings(
        android: AndroidInitializationSettings(_androidIcon),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: true,
          requestBadgePermission: true,
          requestSoundPermission: true,
        ),
      );
      await _plugin.initialize(settings: settings);
      return true;
    } catch (e) {
      debugPrint('[Notifications] init error: $e');
      return false;
    }
  }

  static Future<void> requestPermissions() async {
    if (kIsWeb) return;

    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    await android?.requestNotificationsPermission();

    final ios = _plugin.resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin>();
    await ios?.requestPermissions(
      alert: true,
      badge: true,
      sound: true,
    );
  }

  /// Deja programados los [reminders] futuros más próximos y cancela los
  /// pendientes que ya no estén en la lista (comidas borradas, categorías con
  /// el aviso desactivado). No lanza: un aviso fallido no debe impedir guardar
  /// una comida.
  static Future<void> syncMealReminders(List<MealReminder> reminders) async {
    if (!await initialize()) return;

    final now = DateTime.now();
    final wanted = reminders.where((r) => r.notifyAt.isAfter(now)).toList()
      ..sort((a, b) => a.notifyAt.compareTo(b.notifyAt));
    if (wanted.length > _maxScheduled) {
      wanted.removeRange(_maxScheduled, wanted.length);
    }
    final wantedIds = {for (final r in wanted) r.id};

    try {
      final pending = await _plugin.pendingNotificationRequests();
      for (final p in pending) {
        if (!wantedIds.contains(p.id)) await _plugin.cancel(id: p.id);
      }
    } catch (e) {
      debugPrint('[Notifications] cancel error: $e');
    }

    // Reprogramar un id ya pendiente lo reemplaza (no lo duplica).
    for (final r in wanted) {
      try {
        await _schedule(r);
      } catch (e) {
        debugPrint('[Notifications] schedule error (${r.id}): $e');
      }
    }
  }

  static Future<void> _schedule(MealReminder r) {
    const details = NotificationDetails(
      android: AndroidNotificationDetails(
        'meal_reminders',
        'Recordatorios de comidas',
        channelDescription: 'Notificaciones para recordatorios de alimentación',
        importance: Importance.high,
        priority: Priority.high,
      ),
      iOS: DarwinNotificationDetails(),
    );

    return _plugin.zonedSchedule(
      id: r.id,
      title: '🍽️ ${r.categoryName}',
      body: r.minutesBefore > 0
          ? 'En ${r.minutesBefore} min: ${r.mealTitle}'
          : r.mealTitle,
      scheduledDate: tz.TZDateTime.from(r.notifyAt, tz.local),
      notificationDetails: details,
      // Inexacta a propósito: las alarmas exactas requieren USE_EXACT_ALARM,
      // que Google Play restringe a apps de despertador/calendario. Android
      // puede retrasar el aviso: suelen ser minutos con el teléfono en uso,
      // pero el sistema admite hasta una hora para alarmas inexactas.
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    );
  }
}
