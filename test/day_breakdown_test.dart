import 'package:flutter_test/flutter_test.dart';
import 'package:screen_time_tracker/providers/screen_time_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ScreenTimeProvider Day Breakdown & Navigation', () {
    test('Correctly identifies single day, today, and yesterday', () {
      final provider = ScreenTimeProvider(autoInitialize: false);

      expect(provider.isViewingSingleDay, isTrue);
      expect(provider.isViewingToday, isTrue);
      expect(provider.isViewingYesterday, isFalse);
      expect(provider.canSelectNextDay, isFalse);
      expect(provider.selectedDayTitle, 'Today');

      // Test process name formatting
      expect(provider.formatProcessName('chrome'), 'Google Chrome');
      expect(provider.formatProcessName('Code'), 'VS Code');
      expect(provider.formatProcessName('spotify'), 'Spotify');
    });
  });
}

