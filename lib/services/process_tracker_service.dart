import 'dart:async';
import 'dart:ffi';
import 'package:flutter/foundation.dart';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';
import '../models/app_usage.dart';
import '../models/app_block.dart';
import 'database_service.dart';
import 'block_service.dart';

/// Service to track the currently active window/process on Windows
class ProcessTrackerService {
  Timer? _trackingTimer;
  Timer? _flushTimer;
  String? _currentProcessName;
  DateTime? _currentProcessStartTime;
  bool _isTickInProgress = false;
  bool _isFlushInProgress = false;
  int _trackingIntervalSeconds = 1;
  final int _flushIntervalSeconds = 5;
  int _idleTimeoutMinutes = 5;
  
  // Notification fields
  bool _enableDailyGoal = false;
  int _dailyGoalHours = 4;
  bool _enableBreakReminders = false;
  int _breakReminderIntervalMinutes = 60;
  
  int _continuousActiveSeconds = 0;
  int _consecutiveNoHwndSeconds = 0;
  int _consecutiveNullWindowSeconds = 0;
  bool _dailyGoalTriggered = false;

  bool _pauseOnLock = true;
  bool _isTracking = false;

  // Cached foreground window metadata to avoid repeated kernel process inspection
  int _lastForegroundHwnd = 0;
  String _cachedHwndProcessName = 'unknown';
  String? _cachedHwndProcessPath;
  DateTime? _cachedTotalDate;
  int _cachedTotalSecondsToday = 0;
  DateTime? _cachedProcessTotalsDate;
  DateTime? _pendingUsageDate;
  final Map<String, int> _cachedProcessTotalsToday = {};
  final Map<String, int> _pendingUsageSecondsByProcess = {};
  final Map<String, String> _pendingWindowTitleByProcess = {};
  final Map<String, String?> _pendingAppPathByProcess = {};

  final Map<String, DateTime> _blockGraceStartedAt = {};
  final Map<String, DateTime> _blockCooldownUntil = {};
  final Set<String> _blockFinalWarningSent = {};
  final int _blockGraceSeconds = 20;
  final int _blockCooldownSeconds = 20;

  // Custom ignored apps from user settings
  List<String> customIgnoredApps = [];

  // Blocking Rules
  List<AppBlock> blockRules = [];

  final DatabaseService _databaseService = DatabaseService.instance;

  // Callbacks
  Function(String processName, String windowTitle)? onActiveWindowChanged;
  Function(int totalSecondsToday)? onTotalTimeUpdated;
  Function(int breakMinutes)? onBreakReminderReached;
  Function(int goalHours)? onDailyGoalReached;
  Function(String processName, int graceSeconds)? onBlockedAppGraceStarted;
  Function(String processName, int secondsRemaining)? onBlockedAppGraceWarning;
  Function(String processName)? onBlockedAppAttempt;

  bool get isTracking => _isTracking;
  int get trackingInterval => _trackingIntervalSeconds;

  @visibleForTesting
  int get continuousActiveSeconds => _continuousActiveSeconds;

  @visibleForTesting
  set continuousActiveSeconds(int value) => _continuousActiveSeconds = value;

  @visibleForTesting
  int get consecutiveNoHwndSeconds => _consecutiveNoHwndSeconds;

  @visibleForTesting
  set consecutiveNoHwndSeconds(int value) => _consecutiveNoHwndSeconds = value;

  @visibleForTesting
  static int calculateBreakResetThresholdSeconds(int idleTimeoutMinutes) {
    if (idleTimeoutMinutes > 0 && idleTimeoutMinutes * 60 < 120) {
      return idleTimeoutMinutes * 60;
    }
    return 120; // Default: 2 minutes of sustained inactivity constitutes a break
  }

  @visibleForTesting
  static bool shouldResetContinuousActive({
    required int idleSeconds,
    required int consecutiveNoHwndSeconds,
    required bool pauseOnLock,
    required int breakResetThresholdSeconds,
  }) {
    if (idleSeconds >= breakResetThresholdSeconds) {
      return true;
    }
    if (pauseOnLock && consecutiveNoHwndSeconds >= breakResetThresholdSeconds) {
      return true;
    }
    return false;
  }

  @visibleForTesting
  static bool shouldTriggerBreakReminder({
    required bool enableBreakReminders,
    required int breakReminderIntervalMinutes,
    required int continuousActiveSeconds,
  }) {
    if (!enableBreakReminders || breakReminderIntervalMinutes <= 0) {
      return false;
    }
    return continuousActiveSeconds >= breakReminderIntervalMinutes * 60;
  }

  @visibleForTesting
  void updateContinuousActiveAndReminders({
    required int idleSeconds,
    required int consecutiveNoHwndSeconds,
    int? customBreakResetThreshold,
  }) {
    final breakResetThreshold = customBreakResetThreshold ??
        calculateBreakResetThresholdSeconds(_idleTimeoutMinutes);

    final isBreak = shouldResetContinuousActive(
      idleSeconds: idleSeconds,
      consecutiveNoHwndSeconds: consecutiveNoHwndSeconds,
      pauseOnLock: _pauseOnLock,
      breakResetThresholdSeconds: breakResetThreshold,
    );

    if (isBreak) {
      _continuousActiveSeconds = 0;
    } else {
      _continuousActiveSeconds += _trackingIntervalSeconds;

      if (shouldTriggerBreakReminder(
        enableBreakReminders: _enableBreakReminders,
        breakReminderIntervalMinutes: _breakReminderIntervalMinutes,
        continuousActiveSeconds: _continuousActiveSeconds,
      )) {
        onBreakReminderReached?.call(_breakReminderIntervalMinutes);
        _continuousActiveSeconds = 0;
      }
    }
  }

  @visibleForTesting
  static bool matchesRuleProcess(String processName, String ruleProcessName) {
    final normalizedProcess = _normalizeProcessForMatch(processName);
    final normalizedRule = _normalizeProcessForMatch(ruleProcessName);
    if (normalizedProcess.isEmpty || normalizedRule.isEmpty) {
      return false;
    }
    return normalizedProcess == normalizedRule ||
        normalizedProcess.contains(normalizedRule);
  }

  @visibleForTesting
  static bool isTimeInWindowMinutes(int nowMin, int startMin, int endMin) {
    if (startMin <= endMin) {
      return nowMin >= startMin && nowMin <= endMin;
    }
    // Overnight block (e.g., 22:00 to 06:00)
    return nowMin >= startMin || nowMin <= endMin;
  }

  @visibleForTesting
  static int applyUsageDelta(int currentSeconds, int deltaSeconds) {
    if (deltaSeconds <= 0) {
      return currentSeconds;
    }
    return currentSeconds + deltaSeconds;
  }

  static String _normalizeProcessForMatch(String value) {
    final normalized = value.trim().toLowerCase();
    if (normalized.endsWith('.exe')) {
      return normalized.substring(0, normalized.length - 4);
    }
    return normalized;
  }

  String _normalizeProcessName(String value) {
    return _normalizeProcessForMatch(value);
  }

  DateTime _dateOnly(DateTime value) {
    return DateTime(value.year, value.month, value.day);
  }

  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  Future<void> _syncDailyTotals(DateTime now) async {
    final today = _dateOnly(now);

    if (_cachedTotalDate != null && !_isSameDay(_cachedTotalDate!, today)) {
      await _flushPendingUsage(force: true);
      _pendingUsageDate = null;
      _blockGraceStartedAt.clear();
      _blockCooldownUntil.clear();
      _blockFinalWarningSent.clear();
    }

    if (_cachedTotalDate == null || !_isSameDay(_cachedTotalDate!, today)) {
      _cachedTotalDate = today;
      _cachedTotalSecondsToday = await _databaseService.getTotalUsageForDate(today);
      _dailyGoalTriggered = false;
      onTotalTimeUpdated?.call(_cachedTotalSecondsToday);
    }

    await _syncProcessTotalsForDay(today);
  }

  Future<void> _syncProcessTotalsForDay(DateTime day) async {
    if (_cachedProcessTotalsDate != null && _isSameDay(_cachedProcessTotalsDate!, day)) {
      return;
    }

    final usageForDay = await _databaseService.getUsageForDate(day);
    _cachedProcessTotalsToday
      ..clear()
      ..addEntries(
        usageForDay.map(
          (usage) => MapEntry(
            _normalizeProcessName(usage.processName),
            usage.usageSeconds,
          ),
        ),
      );
    _cachedProcessTotalsDate = day;
  }

  void _bufferUsage(WindowInfo windowInfo, DateTime now) {
    final today = _dateOnly(now);

    if (_pendingUsageDate != null && !_isSameDay(_pendingUsageDate!, today)) {
      unawaited(_flushPendingUsage(force: true));
      _pendingUsageDate = today;
    } else {
      _pendingUsageDate ??= today;
    }

    final process = _normalizeProcessName(windowInfo.processName);
    if (process.isEmpty) {
      return;
    }

    _pendingUsageSecondsByProcess[process] =
        applyUsageDelta(_pendingUsageSecondsByProcess[process] ?? 0, _trackingIntervalSeconds);
    _pendingWindowTitleByProcess[process] = windowInfo.windowTitle;
    if (windowInfo.processPath != null && windowInfo.processPath!.isNotEmpty) {
      _pendingAppPathByProcess[process] = windowInfo.processPath;
    }

    _cachedProcessTotalsToday[process] =
        applyUsageDelta(_cachedProcessTotalsToday[process] ?? 0, _trackingIntervalSeconds);
  }

  Future<void> _flushPendingUsage({bool force = false}) async {
    if (_isFlushInProgress) {
      return;
    }

    if (_pendingUsageSecondsByProcess.isEmpty) {
      return;
    }

    _isFlushInProgress = true;

    final flushDate = _pendingUsageDate ?? _cachedTotalDate ?? _dateOnly(DateTime.now());
    final flushTimestamp = DateTime.now();
    final pendingSeconds = Map<String, int>.from(_pendingUsageSecondsByProcess);
    final pendingTitles = Map<String, String>.from(_pendingWindowTitleByProcess);
    final pendingPaths = Map<String, String?>.from(_pendingAppPathByProcess);

    _pendingUsageSecondsByProcess.clear();
    _pendingWindowTitleByProcess.clear();
    _pendingAppPathByProcess.clear();

    try {
      final entries = pendingSeconds.entries
          .where((entry) => entry.value > 0)
          .map(
            (entry) => AppUsage(
              processName: entry.key,
              windowTitle: pendingTitles[entry.key] ?? entry.key,
              appPath: pendingPaths[entry.key],
              usageSeconds: entry.value,
              date: flushDate,
              lastActive: flushTimestamp,
            ),
          )
          .toList();

      if (entries.isNotEmpty) {
        await _databaseService.upsertAppUsageBatch(entries);
      }
    } catch (e) {
      // Re-queue entries on failure so data is not lost.
      for (final entry in pendingSeconds.entries) {
        _pendingUsageSecondsByProcess[entry.key] =
            applyUsageDelta(_pendingUsageSecondsByProcess[entry.key] ?? 0, entry.value);
      }
      _pendingWindowTitleByProcess.addAll(pendingTitles);
      _pendingAppPathByProcess.addAll(pendingPaths);
      if (!force) {
        debugPrint('Pending usage flush failed: $e');
      }
    } finally {
      _isFlushInProgress = false;
    }
  }

  Future<bool> _handleBlockedProcess(String processName, DateTime now) async {
    final normalizedProcess = _normalizeProcessName(processName);
    if (normalizedProcess.isEmpty) {
      return false;
    }

    final cooldownUntil = _blockCooldownUntil[normalizedProcess];
    if (cooldownUntil != null && now.isBefore(cooldownUntil)) {
      return true;
    }

    final graceStart = _blockGraceStartedAt[normalizedProcess];
    if (graceStart == null) {
      _blockGraceStartedAt[normalizedProcess] = now;
      _blockFinalWarningSent.remove(normalizedProcess);
      onBlockedAppGraceStarted?.call(processName, _blockGraceSeconds);
      return true;
    }

    final elapsed = now.difference(graceStart).inSeconds;
    final remaining = _blockGraceSeconds - elapsed;
    if (remaining > 0) {
      if (remaining <= 5 && !_blockFinalWarningSent.contains(normalizedProcess)) {
        _blockFinalWarningSent.add(normalizedProcess);
        onBlockedAppGraceWarning?.call(processName, remaining);
      }
      return true;
    }

    final blocked = await BlockService.blockProcess(processName);
    _blockGraceStartedAt.remove(normalizedProcess);
    _blockFinalWarningSent.remove(normalizedProcess);
    _blockCooldownUntil[normalizedProcess] =
        now.add(Duration(seconds: _blockCooldownSeconds));

    if (blocked) {
      onBlockedAppAttempt?.call(processName);
    }

    return true;
  }

  void _clearBlockGraceForProcess(String processName) {
    final normalizedProcess = _normalizeProcessName(processName);
    if (normalizedProcess.isEmpty) {
      return;
    }
    _blockGraceStartedAt.remove(normalizedProcess);
    _blockFinalWarningSent.remove(normalizedProcess);
  }

  /// Get the current foreground window information
  WindowInfo? getForegroundWindowInfo() {
    try {
      final hwnd = GetForegroundWindow();
      if (hwnd == 0) {
        _lastForegroundHwnd = 0;
        return null;
      }

      // Get window title
      final titleLength = GetWindowTextLength(hwnd);
      if (titleLength == 0) return null;

      final titleBuffer = wsalloc(titleLength + 1);
      GetWindowText(hwnd, titleBuffer, titleLength + 1);
      final windowTitle = titleBuffer.toDartString();
      free(titleBuffer);

      String processName;
      String? processPath;

      // If foreground window has not changed, reuse cached process name and path
      if (hwnd == _lastForegroundHwnd && _cachedHwndProcessName != 'unknown') {
        processName = _cachedHwndProcessName;
        processPath = _cachedHwndProcessPath;
      } else {
        // Window changed: inspect process via Win32 API
        final processIdPtr = calloc<DWORD>();
        GetWindowThreadProcessId(hwnd, processIdPtr);
        final processId = processIdPtr.value;
        free(processIdPtr);

        if (processId == 0) return null;

        final hProcess = OpenProcess(
          PROCESS_QUERY_LIMITED_INFORMATION,
          FALSE,
          processId,
        );

        if (hProcess == 0) return null;

        processName = 'unknown';
        final pathBuffer = wsalloc(MAX_PATH);
        final pathSize = calloc<DWORD>();
        pathSize.value = MAX_PATH;

        if (QueryFullProcessImageName(hProcess, 0, pathBuffer, pathSize) != 0) {
          processPath = pathBuffer.toDartString();
          final parts = processPath.split('\\');
          if (parts.isNotEmpty) {
            processName = _normalizeProcessName(parts.last);
          }
        }

        free(pathBuffer);
        free(pathSize);
        CloseHandle(hProcess);

        _lastForegroundHwnd = hwnd;
        _cachedHwndProcessName = processName;
        _cachedHwndProcessPath = processPath;
      }

      // Filter out system processes and empty windows
      if (_shouldIgnoreProcess(processName, windowTitle)) {
        return null;
      }

      return WindowInfo(
        processName: processName,
        windowTitle: windowTitle,
        processPath: processPath,
      );
    } catch (e) {
      debugPrint('Error getting foreground window: $e');
      return null;
    }
  }

  bool _shouldIgnoreProcess(String processName, String windowTitle) {
    final normalizedProcess = _normalizeProcessName(processName);

    // Ignore empty or minimal window titles
    if (windowTitle.isEmpty || windowTitle.length < 2) return true;

    // Ignore common system processes
    final ignoredProcesses = [
      'searchhost',
      'shellexperiencehost',
      'startmenuexperiencehost',
      'lockapp',
      'textinputhost',
      'systemsettings',
      'applicationframehost',
    ];

    // Check built-in ignored processes
    if (ignoredProcesses.any(
      (p) => normalizedProcess.contains(p),
    )) {
      return true;
    }

    // Check user-defined ignored apps
    if (customIgnoredApps.any(
      (app) {
        final ignoredProcess = _normalizeProcessName(app);
        if (ignoredProcess.isEmpty) return false;
        return normalizedProcess == ignoredProcess ||
            normalizedProcess.contains(ignoredProcess) ||
            ignoredProcess.contains(normalizedProcess);
      },
    )) {
      return true;
    }

    return false;
  }

  /// Get system idle time in seconds
  int _getIdleTimeSeconds() {
    try {
      final lastInputInfo = calloc<LASTINPUTINFO>();
      lastInputInfo.ref.cbSize = sizeOf<LASTINPUTINFO>();

      if (GetLastInputInfo(lastInputInfo) != 0) {
        final tickCount = GetTickCount();
        final dwTime = lastInputInfo.ref.dwTime;
        free(lastInputInfo);
        final idleMilliseconds = (tickCount >= dwTime) ? tickCount - dwTime : 0;
        return idleMilliseconds ~/ 1000;
      }
      free(lastInputInfo);
    } catch (e) {
      debugPrint('Error getting idle time: $e');
    }
    return 0; // Assume not idle on error
  }

  /// Start tracking active windows
  void startTracking() {
    if (_isTracking) return;

    _isTracking = true;
    _isTickInProgress = false;
    _isFlushInProgress = false;
    _trackingTimer = Timer.periodic(
      Duration(seconds: _trackingIntervalSeconds),
      (_) async {
        if (_isTickInProgress) {
          return;
        }

        _isTickInProgress = true;
        try {
          await _trackActiveWindow();
        } finally {
          _isTickInProgress = false;
        }
      },
    );

    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(
      Duration(seconds: _flushIntervalSeconds),
      (_) {
        unawaited(_flushPendingUsage());
      },
    );

    unawaited(_syncDailyTotals(DateTime.now()));

    debugPrint('Process tracking started');
  }

  /// Stop tracking
  void stopTracking() {
    _isTracking = false;
    _trackingTimer?.cancel();
    _trackingTimer = null;
    _flushTimer?.cancel();
    _flushTimer = null;
    _isTickInProgress = false;
    _consecutiveNoHwndSeconds = 0;
    _consecutiveNullWindowSeconds = 0;

    // Save current session before stopping
    unawaited(_saveCurrentSession());
    unawaited(_flushPendingUsage(force: true));
    debugPrint('Process tracking stopped');
  }

  Future<void> _trackActiveWindow() async {
    final now = DateTime.now();
    await _syncDailyTotals(now);

    final idleSeconds = _getIdleTimeSeconds();
    final hwnd = GetForegroundWindow();

    if (hwnd == 0) {
      _consecutiveNoHwndSeconds += _trackingIntervalSeconds;
    } else {
      _consecutiveNoHwndSeconds = 0;
    }

    // Process continuous screen activity & break reminders
    updateContinuousActiveAndReminders(
      idleSeconds: idleSeconds,
      consecutiveNoHwndSeconds: _consecutiveNoHwndSeconds,
    );

    // Pause tracking when user is idle for configured timeout
    if (_idleTimeoutMinutes > 0 && idleSeconds >= _idleTimeoutMinutes * 60) {
      await _saveCurrentSession();
      return;
    }

    // When pauseOnLock is enabled and no window is in foreground for >= 3 seconds,
    // save the current session so lock screen or long desktop idle isn't logged.
    if (_pauseOnLock && _consecutiveNoHwndSeconds >= 3) {
      await _saveCurrentSession();
      return;
    }

    // If hwnd is 0 momentarily (1-2s transition), avoid closing session prematurely.
    if (hwnd == 0) {
      return;
    }

    final windowInfo = getForegroundWindowInfo();
    if (windowInfo == null) {
      _consecutiveNullWindowSeconds += _trackingIntervalSeconds;
      if (_consecutiveNullWindowSeconds >= 3) {
        await _saveCurrentSession();
      }
      return;
    }

    _consecutiveNullWindowSeconds = 0;

    // --- Blocking Check ---
    if (await _shouldBlockProcess(windowInfo.processName)) {
      await _handleBlockedProcess(windowInfo.processName, now);
      return;
    } else {
      _clearBlockGraceForProcess(windowInfo.processName);
    }

    // Check if the active window changed
    if (_currentProcessName != windowInfo.processName) {
      // Save the previous session
      await _saveCurrentSession();

      // Start new session
      _currentProcessName = windowInfo.processName;
      _currentProcessStartTime = now;

      onActiveWindowChanged?.call(
        windowInfo.processName,
        windowInfo.windowTitle,
      );
    }

    // Record usage for current process
    if (_currentProcessName != null) {
      _bufferUsage(windowInfo, now);

      // Update total usage from in-memory cache to avoid per-tick read queries.
      _cachedTotalSecondsToday =
          applyUsageDelta(_cachedTotalSecondsToday, _trackingIntervalSeconds);
      onTotalTimeUpdated?.call(_cachedTotalSecondsToday);

      // Daily Goal
      if (_enableDailyGoal && _dailyGoalHours > 0 && !_dailyGoalTriggered) {
        if (_cachedTotalSecondsToday >= _dailyGoalHours * 3600) {
          onDailyGoalReached?.call(_dailyGoalHours);
          _dailyGoalTriggered = true; // Only trigger once per day
        }
      }
    }
  }

  Future<void> _saveCurrentSession() async {
    if (_currentProcessName == null || _currentProcessStartTime == null) return;

    await _flushPendingUsage(force: true);

    // Session data is saved incrementally via buffered ticks and explicit flushes.
    _currentProcessName = null;
    _currentProcessStartTime = null;
  }

  /// Set tracking interval in seconds
  void setTrackingInterval(int seconds) {
    if (seconds <= 0 || _trackingIntervalSeconds == seconds) {
      return;
    }

    _trackingIntervalSeconds = seconds;
    if (_isTracking) {
      stopTracking();
      startTracking();
    }
  }

  /// Set idle timeout in minutes
  void setIdleTimeout(int minutes) {
    if (minutes == _idleTimeoutMinutes) {
      return;
    }
    _idleTimeoutMinutes = minutes;
  }

  void setPauseOnLock(bool value) {
    if (_pauseOnLock == value) {
      return;
    }
    _pauseOnLock = value;
  }

  Future<bool> _shouldBlockProcess(String processName) async {
    final now = DateTime.now();
    final timeNowMin = now.hour * 60 + now.minute;
    final normalizedProcess = _normalizeProcessName(processName);

    for (final rule in blockRules) {
      if (!rule.isEnabled) continue;
      final normalizedRule = _normalizeProcessName(rule.processName);
      if (normalizedRule.isEmpty) continue;

      if (!matchesRuleProcess(normalizedProcess, normalizedRule)) {
        continue;
      }

      // 1. Check Schedule Block
      if (rule.blockStartMinutes != null && rule.blockEndMinutes != null) {
        if (_isTimeBetween(timeNowMin, rule.blockStartMinutes!, rule.blockEndMinutes!)) {
          return true;
        }
      }

      // 2. Check Daily Limit
      if (rule.dailyLimitSeconds != null) {
        final usageToday = _cachedProcessTotalsToday[normalizedRule] ?? 0;
        if (usageToday >= rule.dailyLimitSeconds!) {
          return true;
        }
      }
    }
    return false;
  }

  bool _isTimeBetween(int nowMin, int startMin, int endMin) {
    return isTimeInWindowMinutes(nowMin, startMin, endMin);
  }

  void configureNotifications({
    required bool enableDailyGoal,
    required int dailyGoalHours,
    required bool enableBreakReminders,
    required int breakReminderIntervalMinutes,
  }) {
    _enableDailyGoal = enableDailyGoal;
    _dailyGoalHours = dailyGoalHours;
    _enableBreakReminders = enableBreakReminders;
    _breakReminderIntervalMinutes = breakReminderIntervalMinutes;
  }

  void dispose() {
    stopTracking();
  }
}

/// Information about a window
class WindowInfo {
  final String processName;
  final String windowTitle;
  final String? processPath;

  WindowInfo({
    required this.processName,
    required this.windowTitle,
    this.processPath,
  });

  @override
  String toString() {
    return 'WindowInfo(processName: $processName, windowTitle: $windowTitle)';
  }
}
