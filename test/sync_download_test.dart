import 'package:flutter_test/flutter_test.dart';
import 'package:nakano_food/core/services/sync_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Lo que la descarga ("Restaurar desde la nube" y la automática al abrir la
/// app) hace con las filas que llegan de Supabase, contra SQLite de verdad.
///
/// Usa una base en memoria propia y no la de DatabaseHelper: `flutter test`
/// corre los archivos en paralelo y pantry_db_writes_test usa (y borra) esa.
void main() {
  setUpAll(sqfliteFfiInit);

  /// Las tablas de planificación tal como las crea `_createDB` hoy (v5+), o
  /// con el meal_plans de antes de la v5 (title NOT NULL + recipe_id) más las
  /// columnas que le añadió la v6.
  Future<Database> openDb({bool legacyMealPlans = false}) {
    return databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
        onCreate: (db, _) async {
          await db.execute(
              'CREATE TABLE recipes (id TEXT PRIMARY KEY, name TEXT NOT NULL)');
          await db.execute('''
            CREATE TABLE meal_categories (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              updated_at TEXT,
              user_id TEXT,
              synced_at TEXT
            )
          ''');
          await db.execute(legacyMealPlans
              ? '''
            CREATE TABLE meal_plans (
              id TEXT PRIMARY KEY,
              date TEXT NOT NULL,
              category_id TEXT NOT NULL,
              title TEXT NOT NULL,
              notes TEXT,
              recipe_id TEXT,
              user_id TEXT,
              synced_at TEXT,
              updated_at TEXT,
              FOREIGN KEY (category_id) REFERENCES meal_categories(id),
              FOREIGN KEY (recipe_id) REFERENCES recipes(id)
            )
          '''
              : '''
            CREATE TABLE meal_plans (
              id TEXT PRIMARY KEY,
              date TEXT NOT NULL,
              category_id TEXT NOT NULL,
              notes TEXT,
              updated_at TEXT,
              user_id TEXT,
              synced_at TEXT,
              FOREIGN KEY (category_id) REFERENCES meal_categories(id)
            )
          ''');
          await db.execute('''
            CREATE TABLE meal_plan_items (
              id TEXT PRIMARY KEY,
              meal_plan_id TEXT NOT NULL,
              title TEXT NOT NULL,
              recipe_id TEXT,
              sort_order INTEGER DEFAULT 0,
              updated_at TEXT,
              user_id TEXT,
              synced_at TEXT,
              FOREIGN KEY (meal_plan_id) REFERENCES meal_plans(id) ON DELETE CASCADE,
              FOREIGN KEY (recipe_id) REFERENCES recipes(id) ON DELETE SET NULL
            )
          ''');
          await db.insert(
              'meal_categories', {'id': 'meal_desayuno', 'name': 'Desayuno'});
        },
      ),
    );
  }

  /// Una fila de meal_plans como la devuelve Supabase.
  Map<String, dynamic> remotePlan(String id,
          {String category = 'meal_desayuno', String? notes}) =>
      {
        'id': id,
        'date': '2026-11-30',
        'category_id': category,
        'notes': notes,
        'updated_at': '2026-11-30T19:13:03.000Z',
        'user_id': 'user-test',
        'synced_at': null,
      };

  Map<String, dynamic> remoteItem(String id, String planId) => {
        'id': id,
        'meal_plan_id': planId,
        'title': 'Huevos revueltos x3 con 1 pan',
        'recipe_id': null,
        'sort_order': 0,
        'updated_at': '2026-11-30T19:13:03.000Z',
        'user_id': 'user-test',
        'synced_at': null,
      };

  Future<Map<String, Object?>?> planRow(Database db, String id) async {
    final rows =
        await db.query('meal_plans', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : rows.first;
  }

  test('guarda planes y comidas en una base creada desde la v5 (sin title)',
      () async {
    final db = await openDb();
    addTearDown(db.close);

    await SyncService.applyRemoteRows(db, 'meal_plans', [remotePlan('p1')]);
    await SyncService.applyRemoteRows(
        db, 'meal_plan_items', [remoteItem('i1', 'p1')]);

    expect(await planRow(db, 'p1'), isNotNull);
    final items = await db.query('meal_plan_items');
    expect(items.single['meal_plan_id'], 'p1');
  });

  test('en una base anterior a la v5 rellena title, que allí es NOT NULL',
      () async {
    final db = await openDb(legacyMealPlans: true);
    addTearDown(db.close);

    await SyncService.applyRemoteRows(db, 'meal_plans', [remotePlan('p1')]);

    expect((await planRow(db, 'p1'))!['title'], '');
  });

  test('no pisa una fila local con cambios que aún no se subieron', () async {
    final db = await openDb();
    addTearDown(db.close);
    await db.insert('meal_plans', {
      ...remotePlan('p1', notes: 'cambio local'),
      'synced_at': null,
    });

    await SyncService.applyRemoteRows(
        db, 'meal_plans', [remotePlan('p1', notes: 'versión del servidor')]);

    final row = (await planRow(db, 'p1'))!;
    expect(row['notes'], 'cambio local');
    expect(row['synced_at'], isNull, reason: 'sigue pendiente de subir');
  });

  test('actualiza una fila local que ya estaba sincronizada', () async {
    final db = await openDb();
    addTearDown(db.close);
    await db.insert('meal_plans', {
      ...remotePlan('p1', notes: 'vieja'),
      'synced_at': '2026-12-01T00:00:00.000',
    });

    await SyncService.applyRemoteRows(
        db, 'meal_plans', [remotePlan('p1', notes: 'nueva')]);

    final row = (await planRow(db, 'p1'))!;
    expect(row['notes'], 'nueva');
    expect(row['synced_at'], isNot('2026-12-01T00:00:00.000'));
  });

  test('si una fila no se puede guardar, falla la tabla pero guarda el resto',
      () async {
    final db = await openDb();
    addTearDown(db.close);

    await expectLater(
      SyncService.applyRemoteRows(db, 'meal_plans', [
        remotePlan('p1', category: 'categoria-que-no-existe'),
        remotePlan('p2'),
      ]),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('1 de 2'))),
    );

    expect(await planRow(db, 'p1'), isNull);
    expect(await planRow(db, 'p2'), isNotNull);
  });
}
