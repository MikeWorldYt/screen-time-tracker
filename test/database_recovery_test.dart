import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:screen_time_tracker/models/app_usage.dart';
import 'package:screen_time_tracker/services/database_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _schema = '''
CREATE TABLE app_usage (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  process_name TEXT NOT NULL,
  window_title TEXT NOT NULL,
  app_path TEXT,
  usage_seconds INTEGER NOT NULL DEFAULT 0,
  date TEXT NOT NULL,
  last_active TEXT NOT NULL,
  UNIQUE(process_name, date)
)''';

late Directory tempRoot;
late String dbPath;

/// Builds a healthy database the way the app leaves it on disk.
Future<void> seedDatabase({int rows = 20, int version = 2}) async {
  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      version: version,
      onCreate: (d, v) async {
        await d.execute(_schema);
        await d.execute('CREATE INDEX idx_date ON app_usage(date)');
        await d.execute(
          'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
      },
    ),
  );
  for (var i = 0; i < rows; i++) {
    await db.insert('app_usage', {
      'process_name': 'app$i',
      'window_title': 'Window $i',
      'app_path': r'C:\Program Files\App\app.exe',
      'usage_seconds': 60 + i,
      'date': '2026-12-0${1 + (i % 9)}',
      'last_active': '2026-12-01T10:00:00.000',
    });
  }
  await db.insert('settings', {'key': 'retention', 'value': '30'});
  await db.close();
}

void truncateFile() {
  final bytes = File(dbPath).readAsBytesSync();
  File(dbPath).writeAsBytesSync(bytes.sublist(0, (bytes.length * 0.4).round()));
}

/// Leaves the header readable but wrecks data pages, so the file still opens
/// and only a query notices the damage. This is the shape of the reported bug.
void corruptDataPages() {
  final bytes = File(dbPath).readAsBytesSync();
  final damaged = List<int>.from(bytes);
  for (var i = 8192; i < damaged.length && i < 8192 + 4096 * 3; i++) {
    damaged[i] = 0xFF;
  }
  File(dbPath).writeAsBytesSync(damaged);
}

List<File> backupFiles() => tempRoot
    .listSync()
    .whereType<File>()
    .where((f) => f.path.contains('.corrupt-'))
    .toList();

AppUsage usage(String process, int seconds) => AppUsage(
      processName: process,
      windowTitle: process,
      appPath: null,
      usageSeconds: seconds,
      date: DateTime(2026, 12, 19),
      lastActive: DateTime(2026, 12, 19, 10),
    );

/// `flutter test` on Windows does not put sqlite3.dll where the sqlite3
/// package looks for it, so copy the copy bundled with sqflite_common_ffi next
/// to the test runner. Returns why the database tests cannot run, or null.
Future<String?> _prepareSqlite() async {
  try {
    if (Platform.isWindows) {
      final libUri = await Isolate.resolvePackageUri(
        Uri.parse('package:sqflite_common_ffi/sqflite_ffi.dart'),
      );
      if (libUri != null) {
        final source = File('${File.fromUri(libUri).parent.path}'
            '${Platform.pathSeparator}src${Platform.pathSeparator}windows'
            '${Platform.pathSeparator}sqlite3.dll');
        if (source.existsSync()) {
          for (final target in [
            File(Platform.resolvedExecutable).parent.path,
            Directory.current.path,
          ]) {
            try {
              source.copySync('$target${Platform.pathSeparator}sqlite3.dll');
            } catch (_) {
              // Not writable; the next location or the probe below will say.
            }
          }
        }
      }
    }
    sqfliteFfiInit();
    final probe = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await probe.close();
    return null;
  } catch (e) {
    return 'sqlite is not available here: $e';
  }
}

Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sqliteUnavailable = await _prepareSqlite();
  if (sqliteUnavailable != null) {
    print('Database recovery tests skipped: $sqliteUnavailable');
  }

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('stt_db');
    dbPath = '${tempRoot.path}/screen_time.db';
    DatabaseService.resetForTesting();
    DatabaseService.databasePathOverride = dbPath;
  });

  tearDown(() {
    DatabaseService.resetForTesting();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  void dbTest(String description, Future<void> Function() body) {
    test(description, () async {
      if (sqliteUnavailable != null) {
        // Reported once above; nothing to check without a working sqlite.
        return;
      }
      await body();
    });
  }

  group('Database corruption recovery', () {
    test('builds a timestamped backup path', () {
      final path = DatabaseService.corruptBackupPath(
        r'C:\data\screen_time.db',
        DateTime(2026, 12, 16, 5, 30, 9),
      );

      expect(path, r'C:\data\screen_time.db.corrupt-20261216-053009');
    });

    test('detects only corruption result codes', () {
      expect(DatabaseService.isCorruptionCode(11), isTrue);
      expect(DatabaseService.isCorruptionCode(26), isTrue);
      expect(DatabaseService.isCorruptionCode(267), isTrue); // CORRUPT_VTAB
      expect(DatabaseService.isCorruptionCode(779), isTrue); // CORRUPT_INDEX
      expect(DatabaseService.isCorruptionCode(5), isFalse);
      expect(DatabaseService.isCorruptionCode(14), isFalse);
      expect(DatabaseService.isCorruptionCode(null), isFalse);
    });

    dbTest('first run creates a working database', () async {
      final db = await DatabaseService.instance.database;

      final tables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
      );
      expect(
        tables.map((r) => r['name']),
        containsAll(<String>['app_usage', 'settings']),
      );
      expect(await db.getVersion(), 2);
      expect(backupFiles(), isEmpty);

      await DatabaseService.instance.upsertAppUsage(usage('chrome', 45));
      final rows =
          await DatabaseService.instance.getUsageForDate(DateTime(2026, 12, 19));
      expect(rows.single.usageSeconds, 45);
    });

    dbTest('healthy database is opened as-is and keeps its rows', () async {
      await seedDatabase();

      final db = await DatabaseService.instance.database;
      final rows = await db.query('app_usage');
      expect(rows, hasLength(20));
      expect(backupFiles(), isEmpty);
      expect(
        await DatabaseService.instance
            .getTotalUsageForDate(DateTime(2026, 12, 1)),
        greaterThan(0),
      );
    });

    dbTest('truncated database is quarantined and replaced by a working one',
        () async {
      await seedDatabase();
      truncateFile();
      final damaged = File(dbPath).readAsBytesSync();

      final db = await DatabaseService.instance.database;
      expect(await db.query('app_usage'), isEmpty);

      final backups = backupFiles();
      expect(backups, hasLength(1), reason: 'damaged file must be kept');
      expect(backups.single.path, contains('screen_time.db.corrupt-'));
      expect(backups.single.readAsBytesSync(), damaged,
          reason: 'backup must hold the damaged bytes');

      await DatabaseService.instance.upsertAppUsage(usage('chrome', 30));
      final after = await DatabaseService.instance
          .getUsageForDate(DateTime(2026, 12, 19));
      expect(after.single.usageSeconds, 30,
          reason: 'tracking has to work again after recovery');
    });

    dbTest('file that is not a database is quarantined', () async {
      await seedDatabase();
      File(dbPath).writeAsBytesSync(List.generate(8192, (i) => (i * 37) % 251));

      final db = await DatabaseService.instance.database;
      expect(await db.query('app_usage'), isEmpty);
      expect(backupFiles(), hasLength(1));
    });

    dbTest('damage found only by the integrity check is recovered too', () async {
      await seedDatabase(rows: 400);
      corruptDataPages();

      final db = await DatabaseService.instance.database;
      expect(await db.query('app_usage'), isEmpty);
      expect(backupFiles(), hasLength(1));
    });

    dbTest('concurrent callers share a single open', () async {
      await seedDatabase();

      final results = await Future.wait([
        DatabaseService.instance.database,
        DatabaseService.instance.database,
        DatabaseService.instance.database,
      ]);

      expect(identical(results[0], results[1]), isTrue);
      expect(identical(results[1], results[2]), isTrue);
    });

    dbTest('next launch keeps the recovered database and its new data', () async {
      await seedDatabase();
      truncateFile();
      await DatabaseService.instance.database;
      await DatabaseService.instance.upsertAppUsage(usage('code', 120));

      // Simulate the following app launch.
      DatabaseService.resetForTesting();
      DatabaseService.databasePathOverride = dbPath;
      final db = await DatabaseService.instance.database;

      expect(await db.query('app_usage'), hasLength(1));
      expect(backupFiles(), hasLength(1));
    });

    dbTest('close() lets the next caller reopen the same data', () async {
      await seedDatabase();
      await DatabaseService.instance.upsertAppUsage(usage('code', 60));
      await DatabaseService.instance.close();

      final rows = await DatabaseService.instance
          .getUsageForDate(DateTime(2026, 12, 19));
      expect(rows.single.usageSeconds, 60);
    });

    dbTest('an existing database is upgraded without touching its rows', () async {
      await seedDatabase(rows: 0, version: 1);
      final seed = await databaseFactoryFfi.openDatabase(dbPath);
      await seed.insert('app_usage', {
        'process_name': 'Chrome.exe',
        'window_title': 'Chrome',
        'usage_seconds': 30,
        'date': '2026-12-18',
        'last_active': '2026-12-18T10:00:00.000',
      });
      await seed.insert('app_usage', {
        'process_name': 'chrome',
        'window_title': 'Chrome',
        'usage_seconds': 15,
        'date': '2026-12-18',
        'last_active': '2026-12-18T11:00:00.000',
      });
      await seed.close();

      final db = await DatabaseService.instance.database;

      expect(await db.getVersion(), 2);
      final rows = await db.query('app_usage');
      expect(rows, hasLength(1), reason: 'legacy names are merged on upgrade');
      expect(rows.single['process_name'], 'chrome');
      expect(rows.single['usage_seconds'], 45);
      expect(backupFiles(), isEmpty);
    });

    dbTest('an unrelated open failure is re-thrown and nothing is quarantined',
        () async {
      // A directory where the database file should be cannot be opened, and is
      // not a corruption: the app must report it rather than wipe anything.
      Directory(dbPath).createSync();

      await expectLater(
        DatabaseService.instance.database,
        throwsA(isA<Exception>()),
      );
      expect(backupFiles(), isEmpty);
    });
  });
}
