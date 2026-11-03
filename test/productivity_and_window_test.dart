import 'package:screen_time_tracker/services/process_tracker_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screen_time_tracker/models/app_usage.dart';
import 'package:screen_time_tracker/providers/screen_time_provider.dart';
import 'package:screen_time_tracker/providers/settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Productive Apps Matching & Focus Score', () {
    late ScreenTimeProvider provider;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      provider = ScreenTimeProvider(autoInitialize: false);
    });

    test('isAppProductive matches case-insensitively and handles .exe extension', () {
      provider.setProductiveApps(['Code.exe', 'Chrome', 'Slack.exe', 'Notion']);

      // Exact normalized match
      expect(provider.isAppProductive('code'), isTrue);
      expect(provider.isAppProductive('code.exe'), isTrue);
      expect(provider.isAppProductive('CODE.EXE'), isTrue);

      // Display name matches
      expect(provider.isAppProductive('code', 'Visual Studio Code'), isTrue);
      expect(provider.isAppProductive('chrome', 'Google Chrome'), isTrue);
      expect(provider.isAppProductive('slack'), isTrue);
      expect(provider.isAppProductive('notion'), isTrue);

      // Non-productive apps
      expect(provider.isAppProductive('discord'), isFalse);
      expect(provider.isAppProductive('spotify'), isFalse);
      expect(provider.isAppProductive('steam.exe'), isFalse);
    });

    test('isAppProductive returns false when productiveApps list is empty', () {
      provider.setProductiveApps([]);
      expect(provider.hasProductiveApps, isFalse);
      expect(provider.isAppProductive('code'), isFalse);
      expect(provider.isAppProductive('chrome.exe'), isFalse);
    });

    test('focusScore calculates accurately based on aggregated usage', () {
      provider.setProductiveApps(['Code.exe', 'Figma']);

      // Mock aggregated usage
      final app1 = AggregatedAppUsage(
        processName: 'code',
        displayName: 'Visual Studio Code',
        totalSeconds: 3600, // 1 hour
        percentage: 0.5,
      );
      final app2 = AggregatedAppUsage(
        processName: 'figma',
        displayName: 'Figma',
        totalSeconds: 1800, // 30 mins
        percentage: 0.25,
      );
      final app3 = AggregatedAppUsage(
        processName: 'discord',
        displayName: 'Discord',
        totalSeconds: 1800, // 30 mins
        percentage: 0.25,
      );

      provider.setAggregatedUsageForTesting([app1, app2, app3]);

      // Total = 7200 seconds (2h), Productive = 5400 seconds (1.5h)
      // Focus Score = (5400 / 7200) * 100 = 75.0%
      expect(provider.hasProductiveApps, isTrue);
      expect(provider.totalAggregatedSeconds, equals(7200));
      expect(provider.productiveSeconds, equals(5400));
      expect(provider.formattedProductiveTime, equals('1h 30m'));
      expect(provider.focusScore, closeTo(75.0, 0.01));
    });

    test('focusScore returns 0 when no productive apps configured', () {
      provider.setProductiveApps([]);
      final app1 = AggregatedAppUsage(
        processName: 'code',
        displayName: 'Visual Studio Code',
        totalSeconds: 3600,
        percentage: 1.0,
      );
      provider.setAggregatedUsageForTesting([app1]);

      expect(provider.hasProductiveApps, isFalse);
      expect(provider.productiveSeconds, equals(0));
      expect(provider.focusScore, equals(0.0));
    });
  });

  group('SettingsProvider Productive Apps & Weekly Summary', () {
    late SettingsProvider settings;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      settings = SettingsProvider();
      await settings.initialize();
    });

    test('addProductiveApp normalizes executable name and prevents duplicates', () async {
      await settings.addProductiveApp('Code.exe');
      await settings.addProductiveApp('code');
      await settings.addProductiveApp('CODE.EXE');

      expect(settings.productiveApps.length, equals(1));
      expect(settings.productiveApps.first, equals('code'));
      expect(settings.isAppProductive('code'), isTrue);
      expect(settings.isAppProductive('Code.exe'), isTrue);

      await settings.removeProductiveApp('code.exe');
      expect(settings.productiveApps.isEmpty, isTrue);
    });

    test('enableWeeklySummary setting defaults to true and can be toggled', () async {
      expect(settings.enableWeeklySummary, isTrue);

      await settings.setEnableWeeklySummary(false);
      expect(settings.enableWeeklySummary, isFalse);

      await settings.setEnableWeeklySummary(true);
      expect(settings.enableWeeklySummary, isTrue);
    });
  });

  group('Break Reminders Interval & Inactivity Logic', () {
    test('calculateBreakResetThresholdSeconds uses 120s default or smaller idleTimeout', () {
      expect(ProcessTrackerService.calculateBreakResetThresholdSeconds(5), equals(120));
      expect(ProcessTrackerService.calculateBreakResetThresholdSeconds(2), equals(120));
      expect(ProcessTrackerService.calculateBreakResetThresholdSeconds(1), equals(60));
      expect(ProcessTrackerService.calculateBreakResetThresholdSeconds(0), equals(120));
    });

    test('shouldResetContinuousActive handles brief Alt-Tab and sustains breaks', () {
      // 1. Normal active usage
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 0,
          consecutiveNoHwndSeconds: 0,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isFalse,
      );

      // 2. Brief Alt-Tab / Minimize transition (1-2 seconds with hwnd == 0)
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 0,
          consecutiveNoHwndSeconds: 1,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isFalse,
      );
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 0,
          consecutiveNoHwndSeconds: 2,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isFalse,
      );

      // 3. Brief reading pause (30s no input)
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 30,
          consecutiveNoHwndSeconds: 0,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isFalse,
      );

      // 4. Sustained inactivity (2 minutes idle -> break taken)
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 120,
          consecutiveNoHwndSeconds: 0,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isTrue,
      );

      // 5. Sustained lock screen (2 minutes locked -> break taken)
      expect(
        ProcessTrackerService.shouldResetContinuousActive(
          idleSeconds: 0,
          consecutiveNoHwndSeconds: 120,
          pauseOnLock: true,
          breakResetThresholdSeconds: 120,
        ),
        isTrue,
      );
    });

    test('shouldTriggerBreakReminder fires only when enabled and threshold reached', () {
      // Disabled
      expect(
        ProcessTrackerService.shouldTriggerBreakReminder(
          enableBreakReminders: false,
          breakReminderIntervalMinutes: 60,
          continuousActiveSeconds: 3600,
        ),
        isFalse,
      );

      // Not reached (59 min 59 sec)
      expect(
        ProcessTrackerService.shouldTriggerBreakReminder(
          enableBreakReminders: true,
          breakReminderIntervalMinutes: 60,
          continuousActiveSeconds: 3599,
        ),
        isFalse,
      );

      // Reached (60 min)
      expect(
        ProcessTrackerService.shouldTriggerBreakReminder(
          enableBreakReminders: true,
          breakReminderIntervalMinutes: 60,
          continuousActiveSeconds: 3600,
        ),
        isTrue,
      );

      // Past interval (e.g. 61 min)
      expect(
        ProcessTrackerService.shouldTriggerBreakReminder(
          enableBreakReminders: true,
          breakReminderIntervalMinutes: 30,
          continuousActiveSeconds: 1810,
        ),
        isTrue,
      );
    });

    test('updateContinuousActiveAndReminders accumulates across window switches and triggers reminder', () {
      final tracker = ProcessTrackerService();
      int breakReminderFiredMinutes = 0;
      tracker.onBreakReminderReached = (minutes) {
        breakReminderFiredMinutes = minutes;
      };

      tracker.configureNotifications(
        enableDailyGoal: false,
        dailyGoalHours: 4,
        enableBreakReminders: true,
        breakReminderIntervalMinutes: 30, // 1800 seconds
      );

      // Advance active time to 1798 seconds
      tracker.continuousActiveSeconds = 1798;

      // Tick 1: user Alt-Tabs (hwnd == 0 for 1 tick)
      tracker.updateContinuousActiveAndReminders(
        idleSeconds: 0,
        consecutiveNoHwndSeconds: 1,
      );
      expect(tracker.continuousActiveSeconds, equals(1799));
      expect(breakReminderFiredMinutes, equals(0));

      // Tick 2: user lands on target window and continues typing
      tracker.updateContinuousActiveAndReminders(
        idleSeconds: 0,
        consecutiveNoHwndSeconds: 0,
      );
      // Reached 1800 seconds (30 minutes)!
      expect(breakReminderFiredMinutes, equals(30));
      // continuousActiveSeconds resets to 0 to measure next interval
      expect(tracker.continuousActiveSeconds, equals(0));

      // Tick 3: user keeps typing, next interval begins counting
      tracker.updateContinuousActiveAndReminders(
        idleSeconds: 0,
        consecutiveNoHwndSeconds: 0,
      );
      expect(tracker.continuousActiveSeconds, equals(1));

      // Now simulate a 2-minute break away from computer (idle >= 120s)
      tracker.continuousActiveSeconds = 500;
      tracker.updateContinuousActiveAndReminders(
        idleSeconds: 120,
        consecutiveNoHwndSeconds: 0,
      );
      expect(tracker.continuousActiveSeconds, equals(0));
    });
  });
}
