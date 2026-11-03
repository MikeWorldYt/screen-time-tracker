import 'dart:async';

import 'package:flutter/foundation.dart';
import '../models/app_usage.dart';
import '../services/database_service.dart';
import '../services/process_tracker_service.dart';
import '../services/notification_service.dart';
import '../models/app_block.dart';
import 'settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:intl/intl.dart';

class ScreenTimeProvider extends ChangeNotifier {
  final DatabaseService _databaseService = DatabaseService.instance;
  final ProcessTrackerService _processTracker = ProcessTrackerService();

  // Current state
  bool _isTracking = false;
  String _currentApp = '';
  String _currentWindowTitle = '';
  int _liveTodayTotalSeconds = 0;
  int _totalSecondsToday = 0;
  int _currentPeriodTotalSeconds = 0;
  int _previousPeriodTotalSeconds = 0;
  DateTime _selectedDate = DateTime.now();
  int _selectedDays = 1; // 1 = today, common ranges: 7, 14, 30
  bool _isAscending = false;
  int _dataRetentionDays = 30;

  // Usage data
  List<AppUsage> _todayUsage = [];
  List<AggregatedAppUsage> _aggregatedUsage = [];
  List<Map<String, dynamic>> _dailyUsage = [];
  int _dailyUsageWindowDays = 7;
  List<String> _productiveApps = [];

  // Getters
  bool get isTracking => _isTracking;
  String get currentApp => _currentApp;
  String get currentWindowTitle => _currentWindowTitle;
  int get liveTodayTotalSeconds => _liveTodayTotalSeconds;
  int get totalSecondsToday => _totalSecondsToday;
  int get currentPeriodTotalSeconds => _currentPeriodTotalSeconds;
  int get previousPeriodTotalSeconds => _previousPeriodTotalSeconds;
  DateTime get selectedDate => _selectedDate;
  int get selectedDays => _selectedDays;
  bool get isAscending => _isAscending;
  List<AppUsage> get todayUsage => _todayUsage;
  List<AggregatedAppUsage> get aggregatedUsage => _aggregatedUsage;
  List<Map<String, dynamic>> get dailyUsage => _dailyUsage;
  int get dailyUsageWindowDays => _dailyUsageWindowDays;
  bool get isViewingSingleDay => _selectedDays == 1;

  bool get isViewingToday {
    if (!isViewingSingleDay) return false;
    final now = DateTime.now();
    return _selectedDate.year == now.year &&
        _selectedDate.month == now.month &&
        _selectedDate.day == now.day;
  }

  bool get isViewingYesterday {
    if (!isViewingSingleDay) return false;
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    return _selectedDate.year == yesterday.year &&
        _selectedDate.month == yesterday.month &&
        _selectedDate.day == yesterday.day;
  }

  bool get canSelectNextDay {
    if (!isViewingSingleDay) return false;
    final now = DateTime.now();
    final selectedStart = DateTime(_selectedDate.year, _selectedDate.month, _selectedDate.day);
    final todayStart = DateTime(now.year, now.month, now.day);
    return selectedStart.isBefore(todayStart);
  }

  String get selectedDayTitle {
    if (!isViewingSingleDay) {
      return 'Last $_selectedDays Days';
    }
    if (isViewingToday) {
      return 'Today';
    }
    if (isViewingYesterday) {
      return 'Yesterday';
    }
    return DateFormat('EEE, MMM d').format(_selectedDate);
  }

  String get formattedTotalTime {
    final hours = _totalSecondsToday ~/ 3600;
    final minutes = (_totalSecondsToday % 3600) ~/ 60;
    final seconds = _totalSecondsToday % 60;

    if (hours > 0) {
      return '${hours}h ${minutes}m ${seconds}s';
    } else if (minutes > 0) {
      return '${minutes}m ${seconds}s';
    } else {
      return '${seconds}s';
    }
  }

  bool get hasProductiveApps => _productiveApps.isNotEmpty;

  int get totalAggregatedSeconds {
    if (_aggregatedUsage.isEmpty) return 0;
    return _aggregatedUsage.fold<int>(0, (sum, app) => sum + app.totalSeconds);
  }

  int get productiveSeconds {
    if (_productiveApps.isEmpty || _aggregatedUsage.isEmpty) return 0;
    int seconds = 0;
    for (final app in _aggregatedUsage) {
      if (isAppProductive(app.processName, app.displayName)) {
        seconds += app.totalSeconds;
      }
    }
    return seconds;
  }

  String get formattedProductiveTime {
    final s = productiveSeconds;
    final hours = s ~/ 3600;
    final minutes = (s % 3600) ~/ 60;
    if (hours > 0) {
      return '${hours}h ${minutes}m';
    } else if (minutes > 0) {
      return '${minutes}m';
    } else {
      return '${s}s';
    }
  }

  double get focusScore {
    if (_productiveApps.isEmpty) return 0.0;
    final total = totalAggregatedSeconds;
    if (total == 0) return 0.0;
    final score = (productiveSeconds / total) * 100;
    return score.clamp(0.0, 100.0);
  }

  bool isAppProductive(String processName, [String? displayName]) {
    if (_productiveApps.isEmpty) return false;
    final normProcess = _normalizeProcessToken(processName);
    final normDisplay = displayName != null ? displayName.trim().toLowerCase() : '';

    return _productiveApps.any((app) {
      final normTarget = _normalizeProcessToken(app);
      if (normTarget.isEmpty) return false;

      // Match normalized process name (mutual containment or exact match)
      if (normProcess == normTarget ||
          normProcess.contains(normTarget) ||
          normTarget.contains(normProcess)) {
        return true;
      }

      // Match display name
      if (normDisplay.isNotEmpty &&
          (normDisplay == normTarget ||
           normDisplay.contains(normTarget) ||
           normTarget.contains(normDisplay))) {
        return true;
      }

      return false;
    });
  }


  ScreenTimeProvider({SettingsProvider? initialSettings, bool autoInitialize = true}) {
    if (initialSettings != null) {
      applySettings(initialSettings, notifyListenersIfNeeded: false);
    }
    if (autoInitialize) {
      _initialize();
    }
  }

  String _normalizeProcessToken(String value) {
    final normalized = value.trim().toLowerCase();
    if (normalized.endsWith('.exe')) {
      return normalized.substring(0, normalized.length - 4);
    }
    return normalized;
  }

  void applySettings(
    SettingsProvider settings, {
    bool notifyListenersIfNeeded = true,
  }) {
    setTrackingInterval(settings.trackingInterval);
    setIdleTimeout(settings.idleTimeout);
    setIgnoredApps(settings.ignoredApps);

    final productiveChanged =
        !listEquals(_productiveApps, settings.productiveApps);
    if (productiveChanged) {
      _productiveApps = List<String>.from(settings.productiveApps);
    }

    configureNotifications(
      enableDailyGoal: settings.enableDailyGoal,
      dailyGoalHours: settings.dailyGoalHours,
      enableBreakReminders: settings.enableBreakReminders,
      breakReminderIntervalMinutes: settings.breakReminderInterval,
    );

    setPauseOnLock(settings.pauseOnLock);
    setBlockRules(settings.blockRules);
    setShowNotifications(settings.showNotifications);

    if (_dataRetentionDays != settings.dataRetentionDays) {
      _dataRetentionDays = settings.dataRetentionDays;
      unawaited(pruneOldData());
    }

    if (productiveChanged && notifyListenersIfNeeded) {
      notifyListeners();
    }
  }

  Future<void> _initialize() async {
    // Set up callbacks
    _processTracker.onActiveWindowChanged = (processName, windowTitle) {
      _currentApp = processName;
      _currentWindowTitle = windowTitle;
      notifyListeners();
    };

    int tickCount = 0;
    _processTracker.onTotalTimeUpdated = (totalSeconds) {
      final liveChanged = _liveTodayTotalSeconds != totalSeconds;
      _liveTodayTotalSeconds = totalSeconds;

      var selectedRangeChanged = false;
      if (isViewingToday && _totalSecondsToday != totalSeconds) {
        _totalSecondsToday = totalSeconds;
        _currentPeriodTotalSeconds = totalSeconds;
        selectedRangeChanged = true;
      }

      if (liveChanged || selectedRangeChanged) {
        notifyListeners();
      }

      tickCount++;
      if (tickCount >= 5) {
        tickCount = 0;
        if (isViewingToday) {
          refreshData();
        }
      }
    };

    _processTracker.onBreakReminderReached = (minutes) {
      NotificationService().showBreakReminder(minutes);
    };

    _processTracker.onDailyGoalReached = (hours) {
      NotificationService().showDailyGoalReached(hours);
    };

    _processTracker.onBlockedAppGraceStarted = (processName, graceSeconds) {
      NotificationService().showBlockGraceStarted(processName, graceSeconds);
    };

    _processTracker.onBlockedAppGraceWarning = (processName, secondsRemaining) {
      NotificationService().showBlockGraceWarning(processName, secondsRemaining);
    };

    _processTracker.onBlockedAppAttempt = (processName) {
      NotificationService().showBlockedApp(processName);
    };

    // Load initial data
    await loadTodayData();
    await loadPeriodComparison(_selectedDays);
    await loadDailyUsage();

    // Auto-prune old data
    await pruneOldData();

    // Check weekly summary notification
    unawaited(checkWeeklySummaryNotification());

    // Auto-start tracking
    startTracking();
  }

  void startTracking() {
    _processTracker.startTracking();
    _isTracking = true;
    notifyListeners();
  }

  void stopTracking() {
    _processTracker.stopTracking();
    _isTracking = false;
    notifyListeners();
  }

  void toggleTracking() {
    if (_isTracking) {
      stopTracking();
    } else {
      startTracking();
    }
  }

  void toggleSortOrder() {
    _isAscending = !_isAscending;
    _sortAggregatedUsage();
    notifyListeners();
  }

  void _sortAggregatedUsage() {
    if (_isAscending) {
      _aggregatedUsage.sort((a, b) => a.totalSeconds.compareTo(b.totalSeconds));
    } else {
      _aggregatedUsage.sort((a, b) => b.totalSeconds.compareTo(a.totalSeconds));
    }
  }

  // Methods to update settings
  void setTrackingInterval(int seconds) {
    _processTracker.setTrackingInterval(seconds);
  }

  void setIdleTimeout(int minutes) {
    _processTracker.setIdleTimeout(minutes);
  }

  void setIgnoredApps(List<String> apps) {
    final normalizedApps = apps
        .map(_normalizeProcessToken)
        .where((app) => app.isNotEmpty)
        .toList();
    if (listEquals(_processTracker.customIgnoredApps, normalizedApps)) {
      return;
    }
    _processTracker.customIgnoredApps = normalizedApps;
  }

  void configureNotifications({
    required bool enableDailyGoal,
    required int dailyGoalHours,
    required bool enableBreakReminders,
    required int breakReminderIntervalMinutes,
  }) {
    _processTracker.configureNotifications(
      enableDailyGoal: enableDailyGoal,
      dailyGoalHours: dailyGoalHours,
      enableBreakReminders: enableBreakReminders,
      breakReminderIntervalMinutes: breakReminderIntervalMinutes,
    );
  }

  @visibleForTesting
  void setAggregatedUsageForTesting(List<AggregatedAppUsage> usage) {
    _aggregatedUsage = usage;
    notifyListeners();
  }

  void setProductiveApps(List<String> apps) {
    final normalizedApps = apps
        .map((app) => app.trim())
        .where((app) => app.isNotEmpty)
        .toList();
    if (listEquals(_productiveApps, normalizedApps)) {
      return;
    }
    _productiveApps = normalizedApps;
    notifyListeners();
  }

  void setPauseOnLock(bool value) {
    _processTracker.setPauseOnLock(value);
  }

  void setBlockRules(List<AppBlock> rules) {
    _processTracker.blockRules = List<AppBlock>.from(rules);
  }

  void setShowNotifications(bool value) {
    NotificationService().setEnabled(value);
  }

  Future<void> setDataRetentionDays(int days) async {
    if (_dataRetentionDays == days) return;
    _dataRetentionDays = days;
    await pruneOldData();
    notifyListeners();
  }

  Future<void> pruneOldData() async {
    try {
      final deletedCount = await _databaseService.deleteOldRecords(_dataRetentionDays);
      if (deletedCount > 0) {
        debugPrint('Pruned $deletedCount old records (Retention: $_dataRetentionDays days)');
        await loadDailyUsage(_dailyUsageWindowDays);
      }
    } catch (e) {
      debugPrint('Error pruning old data: $e');
    }
  }

  int get trackingInterval => _processTracker.trackingInterval;

  Future<void> loadTodayData() async {
    await loadDataForDate(DateTime.now());
  }

  Future<void> loadDataForDate(DateTime date) async {
    _selectedDays = 1;
    _selectedDate = DateTime(date.year, date.month, date.day);

    await _loadUsageData(_selectedDate, _selectedDate, notifyListenersIfNeeded: false);

    if (isViewingToday) {
      if (_liveTodayTotalSeconds > _totalSecondsToday) {
        _totalSecondsToday = _liveTodayTotalSeconds;
      }
    }

    final previousDay = _selectedDate.subtract(const Duration(days: 1));
    _previousPeriodTotalSeconds = await _databaseService.getTotalUsageForDate(previousDay);
    _currentPeriodTotalSeconds = _totalSecondsToday;

    notifyListeners();
  }

  Future<void> selectPreviousDay() async {
    final prev = _selectedDate.subtract(const Duration(days: 1));
    await loadDataForDate(prev);
  }

  Future<void> selectNextDay() async {
    if (!canSelectNextDay) return;
    final next = _selectedDate.add(const Duration(days: 1));
    await loadDataForDate(next);
  }

  Future<void> loadDataForDays(int days) async {
    if (days == 1) {
      await loadDataForDate(DateTime.now());
      return;
    }

    _selectedDays = days;
    final today = DateTime.now();
    _selectedDate = DateTime(today.year, today.month, today.day);
    final endDate = _selectedDate;
    final startDate = endDate.subtract(Duration(days: days - 1));

    await _loadUsageData(startDate, endDate, notifyListenersIfNeeded: false);
    await loadPeriodComparison(days, notifyListenersIfNeeded: false);

    notifyListeners();
  }

  Future<void> loadPeriodComparison(
    int days, {
    bool notifyListenersIfNeeded = true,
  }) async {
    final comparison = await _databaseService.getPeriodComparison(days);
    _currentPeriodTotalSeconds = comparison['currentTotalSeconds'] ?? 0;
    _previousPeriodTotalSeconds = comparison['previousTotalSeconds'] ?? 0;
    if (notifyListenersIfNeeded) {
      notifyListeners();
    }
  }

  Future<void> _loadUsageData(
    DateTime startDate,
    DateTime endDate, {
    bool notifyListenersIfNeeded = true,
  }) async {
    final usageList = await _databaseService.getUsageForDateRange(startDate, endDate);
    _todayUsage = usageList;

    // Calculate total time
    int totalSeconds = 0;
    for (final usage in usageList) {
      totalSeconds += usage.usageSeconds;
    }
    _totalSecondsToday = totalSeconds;

    // Aggregate by process
    final Map<String, int> processUsage = {};
    for (final usage in usageList) {
      final normalizedName = _normalizeProcessToken(usage.processName);
      if (normalizedName.isEmpty) {
        continue;
      }
      processUsage[normalizedName] =
          (processUsage[normalizedName] ?? 0) + usage.usageSeconds;
    }

    // Convert to aggregated list
    _aggregatedUsage = processUsage.entries.map((entry) {
      final percentage = totalSeconds > 0 
          ? (entry.value / totalSeconds) * 100 
          : 0.0;
      
      return AggregatedAppUsage(
        processName: entry.key,
        displayName: _formatProcessName(entry.key),
        totalSeconds: entry.value,
        percentage: percentage,
      );
    }).toList();

    // Sort by usage
    _sortAggregatedUsage();

    if (notifyListenersIfNeeded) {
      notifyListeners();
    }
  }

  Future<void> loadDailyUsage([int days = 7]) async {
    _dailyUsageWindowDays = days;
    _dailyUsage = await _databaseService.getDailyUsage(days);
    notifyListeners();
  }

  Future<void> refreshData() async {
    await Future.wait([
      isViewingSingleDay
          ? loadDataForDate(_selectedDate)
          : loadDataForDays(_selectedDays),
      loadDailyUsage(_dailyUsageWindowDays),
    ]);
  }

  void setSelectedDate(DateTime date) {
    loadDataForDate(date);
  }

  String _formatProcessName(String processName) => formatProcessName(processName);

  String formatProcessName(String processName) {
    // Convert process names to more readable format
    // e.g., "chrome" -> "Chrome", "Code" -> "VS Code"
    final displayNames = {
      'chrome': 'Google Chrome',
      'firefox': 'Firefox',
      'msedge': 'Microsoft Edge',
      'Code': 'VS Code',
      'WindowsTerminal': 'Terminal',
      'explorer': 'File Explorer',
      'Spotify': 'Spotify',
      'Discord': 'Discord',
      'slack': 'Slack',
      'Teams': 'Microsoft Teams',
      'OUTLOOK': 'Outlook',
      'WINWORD': 'Word',
      'EXCEL': 'Excel',
      'POWERPNT': 'PowerPoint',
      'notepad': 'Notepad',
      'Notion': 'Notion',
      'figma': 'Figma',
    };

    // Check for known apps (case insensitive)
    for (final entry in displayNames.entries) {
      if (processName.toLowerCase() == entry.key.toLowerCase()) {
        return entry.value;
      }
    }

    // Default: capitalize first letter
    if (processName.isEmpty) return processName;
    return processName[0].toUpperCase() + processName.substring(1);
  }


  Future<void> checkWeeklySummaryNotification() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.getBool('enableWeeklySummary') ?? true;
      final showNotifs = prefs.getBool('showNotifications') ?? true;
      if (!enabled || !showNotifs) return;

      final lastSent = prefs.getInt('lastWeeklySummaryNotificationTime');
      final now = DateTime.now();
      if (lastSent != null) {
        final lastDate = DateTime.fromMillisecondsSinceEpoch(lastSent);
        // Only trigger once every 7 days (at least 164 hours)
        if (now.difference(lastDate).inHours < 164) {
          return;
        }
      }

      final usageList = await _databaseService.getDailyUsage(14);
      if (usageList.length < 14) return;

      int prevWeekSeconds = 0;
      for (int i = 0; i < 7; i++) {
        prevWeekSeconds += (usageList[i]['total_seconds'] as int?) ?? 0;
      }

      int thisWeekSeconds = 0;
      for (int i = 7; i < 14; i++) {
        thisWeekSeconds += (usageList[i]['total_seconds'] as int?) ?? 0;
      }

      if (thisWeekSeconds == 0 && prevWeekSeconds == 0) return;

      final thisWeekDailyAvgMin = (thisWeekSeconds / 7 / 60).round();
      final prevWeekDailyAvgMin = (prevWeekSeconds / 7 / 60).round();
      final diffMin = (thisWeekDailyAvgMin - prevWeekDailyAvgMin).abs();
      final isMore = thisWeekDailyAvgMin >= prevWeekDailyAvgMin;

      await NotificationService().showWeeklySummary(
        currentWeekDailyAvgMinutes: thisWeekDailyAvgMin,
        diffDailyAvgMinutes: diffMin,
        isMore: isMore,
        focusScore: hasProductiveApps ? focusScore : null,
      );

      await prefs.setInt('lastWeeklySummaryNotificationTime', now.millisecondsSinceEpoch);
    } catch (e) {
      debugPrint('Error checking weekly summary notification: ');
    }
  }

  @override
  void dispose() {
    _processTracker.dispose();
    super.dispose();
  }
}
