import 'package:flutter_test/flutter_test.dart';
import 'package:screen_time_tracker/services/database_service.dart';

void main() {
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
      expect(DatabaseService.isCorruptionCode(null), isFalse);
    });
  });
}
