import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../config/supabase_config.dart';
import '../database/database_helper.dart';
import '../providers/auth_provider.dart';
import 'image_storage_service.dart';

// ─── Provider ─────────────────────────────────────────────────────────────────

final syncServiceProvider = Provider<SyncService>((ref) {
  final userId = ref.watch(currentUserIdProvider);
  return SyncService(userId: userId, ref: ref);
});

// ─── Sync status ──────────────────────────────────────────────────────────────

enum SyncStatus { idle, syncing, error }

final syncStatusProvider = StateProvider<SyncStatus>((ref) => SyncStatus.idle);

/// `true` mientras corre el primer fullDownload tras iniciar sesión.
/// `_AuthGate` lo usa para mostrar la pantalla de carga bloqueante.
final initialSyncProvider = StateProvider<bool>((ref) => false);

/// Se incrementa cada vez que fullDownload o fullUpload completan con éxito.
/// Los providers de datos lo observan para auto-refrescarse tras un sync manual.
final syncCompletionCountProvider = StateProvider<int>((ref) => 0);

// ─── SyncService ──────────────────────────────────────────────────────────────

/// Upload order respects foreign key constraints:
/// categories → subcategories → products → recipes → meal_categories
/// → meal_plans → shopping_sessions + their child tables.
const _uploadOrder = [
  'product_categories',
  'product_subcategories',
  'products',
  'unit_conversions',
  'nutritional_values',
  'product_price_history',
  'recipes',
  'recipe_ingredients',
  'recipe_steps',
  'recipe_images',
  'recipe_cookings',
  'meal_categories',
  'meal_category_days',
  'meal_plans',
  'meal_plan_items',
  'shopping_sessions',
  'shopping_items',
];

class SyncService {
  final String? userId;
  final Ref ref;

  SyncService({required this.userId, required this.ref});

  SupabaseClient get _client => Supabase.instance.client;

  // ── Public API ──────────────────────────────────────────────────────────────

  /// Call after any local write. Uploads pending rows if online.
  void queueSync() {
    if (userId == null || !SupabaseConfig.isConfigured) return;
    _runSync();
  }

  /// Record a deletion locally so it can be synced to Supabase.
  /// Call this BEFORE deleting the row from SQLite.
  Future<void> recordDeletion(String table, String recordId) async {
    if (userId == null) return;
    final db = await DatabaseHelper.instance.database;
    await db.insert(
      'pending_deletes',
      {
        'id': const Uuid().v4(),
        'table_name': table,
        'record_id': recordId,
        'user_id': userId,
        'deleted_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Clave donde se recuerda quién fue el último usuario que sincronizó
  /// en este dispositivo.
  static const _lastUserKey = 'sync_last_user_id';

  /// Aísla los datos entre cuentas en un mismo dispositivo.
  ///
  /// Sin esto, al cerrar sesión no se limpiaba nada y ninguna consulta local
  /// filtra por `user_id`: la siguiente persona que iniciaba sesión veía la
  /// despensa, las recetas y el historial de compras de la anterior. Y si
  /// editaba cualquier fila, `_claimLocalRecords` se la acababa atribuyendo,
  /// subiendo datos ajenos a su cuenta.
  ///
  /// Debe llamarse ANTES de `fullUpload`, porque es ahí donde se reclaman las
  /// filas huérfanas.
  Future<void> prepareForUser() async {
    if (userId == null) return;

    final prefs = await SharedPreferences.getInstance();
    final lastUser = prefs.getString(_lastUserKey);

    // lastUser == null es un dispositivo que nunca sincronizó: sus datos
    // locales son de quien acaba de entrar (venía de "usar sin cuenta"), así
    // que se conservan y se reclaman como suyos.
    if (lastUser != null && lastUser != userId) {
      debugPrint('[SyncService] cambio de cuenta: se limpian los datos locales');
      try {
        final db = await DatabaseHelper.instance.database;
        for (final table in [..._uploadOrder.reversed, 'pending_deletes']) {
          try {
            await db.delete(table);
          } catch (e) {
            debugPrint('[SyncService] no se pudo limpiar $table: $e');
          }
        }
      } catch (e) {
        debugPrint('[SyncService] error limpiando datos locales: $e');
      }
    }

    await prefs.setString(_lastUserKey, userId!);
  }

  /// Full upload: push all local rows to Supabase (used after login).
  Future<void> fullUpload() async {
    if (userId == null || !SupabaseConfig.isConfigured) return;
    final online = await _isOnline();
    if (!online) return;
    ref.read(syncStatusProvider.notifier).state = SyncStatus.syncing;
    try {
      final db = await DatabaseHelper.instance.database;
      await _claimLocalRecords(db, userId!);
      await _syncDeletions(db, userId!);
      await _uploadPendingImages(db, userId!);

      // Cada tabla se aísla: si una falla (un desajuste de esquema, un dato
      // que el servidor rechaza), las demás se siguen respaldando. Antes una
      // sola excepción abortaba el bucle y todo lo que venía después —
      // recetas, planificación, compras — no se subía nunca.
      final failedTables = <String>[];
      for (final table in _uploadOrder) {
        try {
          await _uploadTable(db, table, userId!);
        } catch (e) {
          debugPrint('[SyncService] fullUpload: falló la tabla $table: $e');
          failedTables.add(table);
        }
      }

      if (failedTables.isNotEmpty) {
        debugPrint(
            '[SyncService] fullUpload incompleto. Tablas sin subir: ${failedTables.join(", ")}');
      }
      ref.read(syncStatusProvider.notifier).state =
          failedTables.isEmpty ? SyncStatus.idle : SyncStatus.error;
      // Se notifica igualmente: lo que sí subió debe refrescar la UI.
      ref.read(syncCompletionCountProvider.notifier).update((v) => v + 1);
    } catch (e, st) {
      debugPrint('[SyncService] fullUpload error: $e\n$st');
      ref.read(syncStatusProvider.notifier).state = SyncStatus.error;
    }
  }

  /// Tiempo mínimo entre dos descargas automáticas (al abrir la app o volver
  /// a ella). La descarga baja todas las tablas completas.
  static const _autoSyncInterval = Duration(minutes: 5);

  // Estáticos a propósito: el provider crea un SyncService nuevo cada vez que
  // cambia el usuario, y estos tienen que valer para toda la app.
  static DateTime? _lastDownloadAt;
  static bool _downloadRunning = false;
  static bool _autoSyncRunning = false;

  /// Sube lo pendiente y después trae lo que haya en el servidor: lo guardado
  /// desde otro dispositivo o directo en la BD. Se llama al abrir la app y al
  /// volver a ella. No hace nada si ya hubo una descarga hace menos de
  /// [_autoSyncInterval] o si hay una en curso (p. ej. la del inicio de sesión).
  Future<void> autoSync() async {
    if (userId == null || !SupabaseConfig.isConfigured) return;
    if (_autoSyncRunning || _downloadRunning) return;
    final last = _lastDownloadAt;
    if (last != null && DateTime.now().difference(last) < _autoSyncInterval) {
      return;
    }
    _autoSyncRunning = true;
    try {
      // Primero se sube: la descarga actualiza las filas locales con la
      // versión del servidor.
      await _runSync();
      await fullDownload();
    } finally {
      _autoSyncRunning = false;
    }
  }

  /// Full download: pull all Supabase rows into local DB (used on new device).
  ///
  /// Devuelve `true` solo si todas las tablas se descargaron completas.
  Future<bool> fullDownload() async {
    if (userId == null || !SupabaseConfig.isConfigured) {
      ref.read(initialSyncProvider.notifier).state = false;
      return false;
    }
    final online = await _isOnline();
    if (!online) {
      ref.read(initialSyncProvider.notifier).state = false;
      return false;
    }
    ref.read(syncStatusProvider.notifier).state = SyncStatus.syncing;
    _downloadRunning = true;
    try {
      final db = await DatabaseHelper.instance.database;
      // Mismo aislamiento que en la subida: una tabla problemática no puede
      // impedir que se restaure el resto.
      final failedTables = <String>[];
      for (final table in _uploadOrder) {
        try {
          await _downloadTable(db, table, userId!);
        } catch (e) {
          debugPrint('[SyncService] fullDownload: falló la tabla $table: $e');
          failedTables.add(table);
        }
      }

      if (failedTables.isNotEmpty) {
        debugPrint(
            '[SyncService] fullDownload incompleto. Tablas sin descargar: ${failedTables.join(", ")}');
      }
      ref.read(syncStatusProvider.notifier).state =
          failedTables.isEmpty ? SyncStatus.idle : SyncStatus.error;
      ref.read(syncCompletionCountProvider.notifier).update((v) => v + 1);
      return failedTables.isEmpty;
    } catch (e, st) {
      debugPrint('[SyncService] fullDownload error: $e\n$st');
      ref.read(syncStatusProvider.notifier).state = SyncStatus.error;
      return false;
    } finally {
      _downloadRunning = false;
      // Se anota aunque haya fallado: así una tabla que falla siempre no
      // provoca una descarga completa cada vez que se vuelve a la app.
      _lastDownloadAt = DateTime.now();
      ref.read(initialSyncProvider.notifier).state = false;
    }
  }

  // ── Private ─────────────────────────────────────────────────────────────────

  Future<void> _runSync() async {
    if (userId == null) return;
    final online = await _isOnline();
    if (!online) return;
    ref.read(syncStatusProvider.notifier).state = SyncStatus.syncing;
    bool hasError = false;
    try {
      final db = await DatabaseHelper.instance.database;
      await _syncDeletions(db, userId!);
      for (final table in _uploadOrder) {
        try {
          await _uploadPending(db, table, userId!);
        } catch (e) {
          debugPrint('[SyncService] _runSync error on table $table: $e');
          hasError = true;
        }
      }
    } catch (e, st) {
      debugPrint('[SyncService] _runSync error: $e\n$st');
      hasError = true;
    }
    ref.read(syncStatusProvider.notifier).state =
        hasError ? SyncStatus.error : SyncStatus.idle;
  }

  /// Sync pending local deletions to Supabase.
  Future<void> _syncDeletions(Database db, String uid) async {
    List<Map<String, dynamic>> pending;
    try {
      pending = await db.query(
        'pending_deletes',
        where: 'user_id = ?',
        whereArgs: [uid],
      );
    } catch (_) {
      return;
    }
    if (pending.isEmpty) return;

    for (final row in pending) {
      final table = row['table_name'] as String;
      final recordId = row['record_id'] as String;
      final deleteId = row['id'] as String;
      try {
        await _client
            .from(table)
            .delete()
            .eq('id', recordId)
            .eq('user_id', uid);
        await db.delete(
          'pending_deletes',
          where: 'id = ?',
          whereArgs: [deleteId],
        );
      } catch (e) {
        debugPrint('[SyncService] delete sync error for $table/$recordId: $e');
      }
    }
  }

  /// Assign user_id to locally-created records that have no user_id yet.
  Future<void> _claimLocalRecords(Database db, String uid) async {
    for (final table in _uploadOrder) {
      if (await _hasColumn(db, table, 'user_id')) {
        await db.execute(
          'UPDATE $table SET user_id = ? WHERE user_id IS NULL',
          [uid],
        );
      }
    }
  }

  /// Upload any local image files to Supabase Storage and replace their paths
  /// with public URLs in the local DB (migration for pre-existing local images).
  Future<void> _uploadPendingImages(Database db, String uid) async {
    // recipe_images table
    final imageRows = await db.query(
      'recipe_images',
      where: "image_path NOT LIKE 'http%' AND (user_id = ? OR user_id IS NULL)",
      whereArgs: [uid],
    );
    for (final row in imageRows) {
      final localPath = row['image_path'] as String;
      final recipeId = row['recipe_id'] as String;
      final id = row['id'] as String;
      final url = await ImageStorageService.uploadImage(
        localPath: localPath,
        userId: uid,
        recipeId: recipeId,
      );
      if (url != null) {
        await db.update(
          'recipe_images',
          {'image_path': url, 'synced_at': null},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
    }

    // main_image_path in recipes table
    final recipeRows = await db.query(
      'recipes',
      columns: ['id', 'main_image_path'],
      where:
          "main_image_path IS NOT NULL AND main_image_path NOT LIKE 'http%' AND (user_id = ? OR user_id IS NULL)",
      whereArgs: [uid],
    );
    for (final row in recipeRows) {
      final localPath = row['main_image_path'] as String;
      final recipeId = row['id'] as String;
      final url = await ImageStorageService.uploadImage(
        localPath: localPath,
        userId: uid,
        recipeId: recipeId,
      );
      if (url != null) {
        await db.update(
          'recipes',
          {'main_image_path': url, 'synced_at': null},
          where: 'id = ?',
          whereArgs: [recipeId],
        );
      }
    }
  }

  /// Upload rows where synced_at IS NULL to Supabase (upsert).
  Future<void> _uploadPending(
      Database db, String table, String uid) async {
    if (!await _hasColumn(db, table, 'synced_at')) return;
    final rows = await db.query(
      table,
      where: 'synced_at IS NULL AND (user_id = ? OR user_id IS NULL)'
          '${_orphanFilter(table)}',
      whereArgs: [uid],
    );
    if (rows.isEmpty) return;

    // Strip SQLite-only columns that don't exist in Supabase
    final cleaned = rows.map((r) => _prepareForSupabase(r, uid, table)).toList();
    await _client.from(table).upsert(cleaned);

    // Solo se sellan las filas que de verdad se subieron. Antes el UPDATE
    // marcaba todo lo que tuviera synced_at IS NULL en ese momento, así que
    // lo que el usuario escribiera durante el viaje de red quedaba marcado
    // como sincronizado sin haber salido — y la siguiente descarga lo
    // sobrescribía con la versión vieja del servidor.
    final uploadedIds =
        rows.map((r) => r['id']).whereType<String>().toList(growable: false);
    if (uploadedIds.isEmpty) return;

    final now = DateTime.now().toIso8601String();
    final placeholders = List.filled(uploadedIds.length, '?').join(', ');
    await db.execute(
      'UPDATE $table SET synced_at = ? WHERE id IN ($placeholders)',
      [now, ...uploadedIds],
    );
  }

  /// Upload ALL rows of a table (used during fullUpload).
  Future<void> _uploadTable(Database db, String table, String uid) async {
    if (!await _hasColumn(db, table, 'user_id')) return;
    final rows = await db.query(
      table,
      where: '(user_id = ? OR user_id IS NULL)${_orphanFilter(table)}',
      whereArgs: [uid],
    );
    if (rows.isEmpty) return;
    final cleaned = rows.map((r) => _prepareForSupabase(r, uid, table)).toList();
    await _client.from(table).upsert(cleaned);

    if (await _hasColumn(db, table, 'synced_at')) {
      // Acotado a las filas subidas, no a toda la tabla: cualquier cosa que
      // el usuario escriba mientras dura el upsert debe seguir pendiente.
      final uploadedIds =
          rows.map((r) => r['id']).whereType<String>().toList(growable: false);
      if (uploadedIds.isEmpty) return;

      final now = DateTime.now().toIso8601String();
      final placeholders = List.filled(uploadedIds.length, '?').join(', ');
      await db.execute(
        'UPDATE $table SET synced_at = ? WHERE id IN ($placeholders)',
        [now, ...uploadedIds],
      );
    }
  }

  /// Download all rows from Supabase and upsert into local DB.
  /// Also removes local rows that no longer exist remotely (deleted on another device).
  Future<void> _downloadTable(
      Database db, String table, String uid) async {
    final List<dynamic> rows;
    try {
      rows = await _client.from(table).select().eq('user_id', uid);
    } catch (e) {
      debugPrint('[SyncService] _downloadTable error for $table: $e');
      return; // table might not exist in Supabase yet
    }

    // Delete local rows whose IDs are not in the remote set.
    // Only considers rows that were previously synced (synced_at IS NOT NULL)
    // to avoid deleting locally-created data that hasn't been uploaded yet.
    if (await _hasColumn(db, table, 'user_id')) {
      final remoteIds =
          rows.map((r) => (r as Map)['id'] as String).toSet();
      final hasSyncedAt = await _hasColumn(db, table, 'synced_at');
      final localRows = await db.query(
        table,
        columns: ['id'],
        where: hasSyncedAt
            ? 'user_id = ? AND synced_at IS NOT NULL'
            : 'user_id = ?',
        whereArgs: [uid],
      );
      for (final row in localRows) {
        final localId = row['id'] as String;
        if (!remoteIds.contains(localId)) {
          await db.delete(table, where: 'id = ?', whereArgs: [localId]);
        }
      }
    }

    await applyRemoteRows(db, table, rows);
  }

  /// Guarda en SQLite las filas de [table] que bajaron de Supabase.
  ///
  /// Lanza [StateError] si alguna no se pudo guardar (las demás quedan
  /// guardadas igual), para que la tabla cuente como fallida.
  @visibleForTesting
  static Future<void> applyRemoteRows(
      Database db, String table, List<dynamic> rows) async {
    final now = DateTime.now().toIso8601String();
    // Solo las columnas legacy que de verdad existen en ESTA base. Una BD
    // creada desde la v5 ya no tiene meal_plans.title: inyectarlo hacía
    // fallar con "no such column: title" todas las filas de meal_plans (y,
    // por la FK, sus meal_plan_items).
    final defaults = <String, Object>{};
    for (final entry in (_localOnlyDefaults[table] ?? const {}).entries) {
      if (await _hasColumn(db, table, entry.key)) {
        defaults[entry.key] = entry.value;
      }
    }
    // Una fila local con synced_at NULL tiene cambios que todavía no subieron
    // (p. ej. porque falló la subida de esa tabla). Pisarla con la versión del
    // servidor los perdería, así que se deja como está y la próxima subida la
    // manda. Importa más desde que la descarga corre sola al abrir la app.
    final hasSyncedAt = await _hasColumn(db, table, 'synced_at');
    var failed = 0;
    Object? firstError;
    for (final row in rows) {
      final map = Map<String, dynamic>.from(row as Map);
      map['synced_at'] = now;
      // Inject defaults for legacy NOT NULL columns that don't exist in Supabase
      for (final entry in defaults.entries) {
        map.putIfAbsent(entry.key, () => entry.value);
      }
      try {
        // Deliberadamente NO se usa ConflictAlgorithm.replace: en SQLite eso
        // es INSERT OR REPLACE, que BORRA la fila antes de reinsertarla. Con
        // las foreign keys activas ese borrado cascadea y se lleva por delante
        // los hijos (nutricionales, ingredientes, pasos…) que quizá todavía no
        // están en el servidor. Actualizar en sitio conserva la fila.
        final updated = await db.update(
          table,
          map,
          where: hasSyncedAt ? 'id = ? AND synced_at IS NOT NULL' : 'id = ?',
          whereArgs: [map['id']],
        );
        if (updated == 0) {
          final existing = await db.query(
            table,
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [map['id']],
            limit: 1,
          );
          // Si existe, es una fila con cambios locales pendientes: se respeta.
          if (existing.isEmpty) await db.insert(table, map);
        }
      } catch (e) {
        failed++;
        firstError ??= e;
        debugPrint('[SyncService] _downloadTable insert error for $table: $e');
      }
    }

    // Antes los fallos por fila solo se imprimían y la tabla contaba como
    // descargada: la restauración decía "correcto" sin haber guardado nada.
    if (failed > 0) {
      throw StateError('$failed de ${rows.length} filas de $table no se '
          'guardaron en local. Primer error: $firstError');
    }
  }

  /// Columns that exist in local SQLite (legacy migrations) but NOT in Supabase.
  static const _localOnlyColumns = <String, List<String>>{
    // meal_plans had title + recipe_id before v5 migration; SQLite can't DROP COLUMN
    'meal_plans': ['title', 'recipe_id'],
    // Estas tablas llevan updated_at en SQLite pero no en Supabase. Enviarlo
    // hacía que PostgREST rechazara el lote entero con PGRST204 y, al no haber
    // try por tabla, se abortaba el resto de la subida.
    // Comprobado contra el esquema real del proyecto el 19-08-2026, no contra
    // supabase/migrations/, que está desactualizado.
    'nutritional_values': ['updated_at'],
    'product_price_history': ['updated_at'],
    'recipe_ingredients': ['updated_at'],
    'recipe_steps': ['updated_at'],
    'recipe_images': ['updated_at'],
  };

  /// Default values for local-only NOT NULL columns when inserting downloaded rows.
  /// Used in _downloadTable to satisfy legacy NOT NULL constraints that can't be
  /// dropped in SQLite.
  static const _localOnlyDefaults = <String, Map<String, Object>>{
    'meal_plans': {'title': ''},
  };

  /// Tablas hijas cuyo padre tiene que existir para poder subirlas:
  /// tabla → (columna FK, tabla padre).
  ///
  /// Antes de c4487bf SQLite no aplicaba las foreign keys, así que
  /// `deleteMealPlan` borraba el plan pero dejaba sus ítems huérfanos en
  /// local. En Supabase el plan ya no existe y, como el upsert va en un solo
  /// lote, un único huérfano hacía fallar la tabla entera con 23503
  /// (meal_plan_items_meal_plan_id_fkey). Las filas huérfanas no se borran
  /// (la app no las muestra); solo se dejan fuera de la subida.
  static const _requiredParents = <String, (String, String)>{
    'meal_plan_items': ('meal_plan_id', 'meal_plans'),
  };

  /// Condición extra para el WHERE de la subida que excluye las filas
  /// huérfanas de [table], o '' si la tabla no está en [_requiredParents].
  String _orphanFilter(String table) {
    final parent = _requiredParents[table];
    if (parent == null) return '';
    final (fk, parentTable) = parent;
    return ' AND $fk IN (SELECT id FROM $parentTable)';
  }

  Map<String, dynamic> _prepareForSupabase(
      Map<String, dynamic> row, String uid, String table) {
    final map = Map<String, dynamic>.from(row);
    map['user_id'] = uid;
    // Remove local-only sync tracking column before uploading
    map.remove('synced_at');
    // Remove columns that only exist locally (legacy migrations)
    for (final col in (_localOnlyColumns[table] ?? [])) {
      map.remove(col);
    }
    return map;
  }

  static Future<bool> _hasColumn(
      Database db, String table, String column) async {
    try {
      final info = await db.rawQuery('PRAGMA table_info($table)');
      return info.any((col) => col['name'] == column);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _isOnline() async {
    final results = await Connectivity().checkConnectivity();
    return results.any((r) => r != ConnectivityResult.none);
  }
}
