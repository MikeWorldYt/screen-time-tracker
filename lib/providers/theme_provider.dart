import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui';

import 'package:ffi/ffi.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:system_theme/system_theme.dart';
import 'package:win32/win32.dart';

class ThemeProvider extends ChangeNotifier with WidgetsBindingObserver {
  static const String _themeModeKey = 'theme_mode';
  static const String _useSystemAccentKey = 'use_system_accent';
  static const String _customAccentKey = 'custom_accent';

  final SharedPreferences _prefs;
  final bool _observeSystemChanges;
  final bool Function()? _systemDarkModeReader;

  ThemeMode _themeMode = ThemeMode.dark;
  bool _useSystemAccentColor = true;
  Color _customAccentColor = Colors.blue;
  SystemAccentColor _systemAccentColor = SystemTheme.accentColor;
  StreamSubscription<SystemAccentColor>? _accentSubscription;
  bool _isDisposed = false;

  /// Optional callback invoked when Windows system theme/colorization changes
  /// so the host window backdrop effect can be re-synchronized.
  VoidCallback? onSystemThemeSynced;

  ThemeProvider(
    this._prefs, {
    bool observeSystemChanges = true,
    bool Function()? systemDarkModeReader,
  })  : _observeSystemChanges = observeSystemChanges,
        _systemDarkModeReader = systemDarkModeReader {
    _loadTheme();
    _loadAccentColor();

    if (_observeSystemChanges) {
      WidgetsBinding.instance.addObserver(this);
      _listenToSystemAccentChanges();
    }
  }

  ThemeMode get themeMode => _themeMode;

  bool get isDarkMode {
    switch (_themeMode) {
      case ThemeMode.light:
        return false;
      case ThemeMode.dark:
        return true;
      case ThemeMode.system:
        return (_systemDarkModeReader ?? _readWindowsSystemDarkMode)();
    }
  }

  bool get isLightMode => !isDarkMode;
  bool get useSystemAccentColor => _useSystemAccentColor;
  Color get customAccentColor => _customAccentColor;
  Color get systemAccentColor => _systemAccentColor.accent;

  AccentColor get effectiveAccentColor {
    if (_useSystemAccentColor) {
      return AccentColor.swatch({
        'darkest': _systemAccentColor.darkest,
        'darker': _systemAccentColor.darker,
        'dark': _systemAccentColor.dark,
        'normal': _systemAccentColor.accent,
        'light': _systemAccentColor.light,
        'lighter': _systemAccentColor.lighter,
        'lightest': _systemAccentColor.lightest,
      });
    }
    return _customAccentColor.toAccentColor();
  }

  void _listenToSystemAccentChanges() {
    if (!Platform.isWindows) return;
    try {
      _accentSubscription = SystemTheme.onChange.listen((accentColor) {
        if (_isDisposed) return;
        _systemAccentColor = accentColor;
        onSystemThemeSynced?.call();
        notifyListeners();
      });
    } catch (_) {
      // Ignore in test environments where plugin event channels are absent.
    }
  }

  @override
  void didChangePlatformBrightness() {
    if (_isDisposed) return;
    unawaited(refreshSystemTheme());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isDisposed) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(refreshSystemTheme());
    }
  }

  Future<void> refreshSystemTheme() async {
    if (_isDisposed) return;
    if (Platform.isWindows) {
      try {
        await SystemTheme.accentColor.load();
        _systemAccentColor = SystemTheme.accentColor;
      } catch (_) {
        // Ignore in test environments where plugin method channels are absent.
      }
    }
    if (_isDisposed) return;
    onSystemThemeSynced?.call();
    notifyListeners();
  }

  static bool _readWindowsSystemDarkMode() {
    if (!Platform.isWindows) {
      return PlatformDispatcher.instance.platformBrightness == Brightness.dark;
    }

    final keyPtr = calloc<HKEY>();
    final subKey =
        TEXT(r'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize');
    final valueName = TEXT('AppsUseLightTheme');
    final data = calloc<DWORD>();
    final dataSize = calloc<DWORD>()..value = sizeOf<DWORD>();
    final type = calloc<DWORD>();

    try {
      final openStatus = RegOpenKeyEx(
        HKEY_CURRENT_USER,
        subKey,
        0,
        KEY_READ,
        keyPtr,
      );
      if (openStatus == ERROR_SUCCESS) {
        final queryStatus = RegQueryValueEx(
          keyPtr.value,
          valueName,
          nullptr,
          type,
          data.cast(),
          dataSize,
        );
        RegCloseKey(keyPtr.value);
        if (queryStatus == ERROR_SUCCESS && type.value == REG_DWORD) {
          return data.value == 0;
        }
      }
    } catch (_) {
      // Fall back to PlatformDispatcher brightness if registry lookup fails.
    } finally {
      free(keyPtr);
      free(subKey);
      free(valueName);
      free(data);
      free(dataSize);
      free(type);
    }

    return PlatformDispatcher.instance.platformBrightness == Brightness.dark;
  }

  void _loadAccentColor() {
    _useSystemAccentColor = _prefs.getBool(_useSystemAccentKey) ?? true;
    final colorValue = _prefs.getInt(_customAccentKey);
    if (colorValue != null) {
      _customAccentColor = Color(colorValue);
    }
  }

  void _loadTheme() {
    final savedMode = _prefs.getString(_themeModeKey);
    if (savedMode != null) {
      switch (savedMode) {
        case 'light':
          _themeMode = ThemeMode.light;
          break;
        case 'dark':
          _themeMode = ThemeMode.dark;
          break;
        case 'system':
          _themeMode = ThemeMode.system;
          break;
        default:
          _themeMode = ThemeMode.dark;
      }
    }
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;

    String modeString;
    switch (mode) {
      case ThemeMode.light:
        modeString = 'light';
        break;
      case ThemeMode.dark:
        modeString = 'dark';
        break;
      case ThemeMode.system:
        modeString = 'system';
        break;
    }

    await _prefs.setString(_themeModeKey, modeString);
    notifyListeners();
  }

  Future<void> setUseSystemAccentColor(bool value) async {
    _useSystemAccentColor = value;
    await _prefs.setBool(_useSystemAccentKey, value);
    if (value && Platform.isWindows) {
      try {
        await SystemTheme.accentColor.load();
        _systemAccentColor = SystemTheme.accentColor;
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> setCustomAccentColor(Color color) async {
    _customAccentColor = color;
    await _prefs.setInt(_customAccentKey, color.toARGB32());
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _accentSubscription?.cancel();
    if (_observeSystemChanges) {
      WidgetsBinding.instance.removeObserver(this);
    }
    super.dispose();
  }
}
