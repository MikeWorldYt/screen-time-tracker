import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_test/flutter_test.dart';
import 'package:screen_time_tracker/main.dart';
import 'package:screen_time_tracker/providers/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ThemeProvider', () {
    test('defaults to dark mode and persists theme mode changes', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final provider = ThemeProvider(prefs, observeSystemChanges: false);

      expect(provider.themeMode, ThemeMode.dark);
      expect(provider.isDarkMode, isTrue);

      await provider.setThemeMode(ThemeMode.light);
      expect(provider.themeMode, ThemeMode.light);
      expect(provider.isDarkMode, isFalse);
      expect(prefs.getString('theme_mode'), equals('light'));

      await provider.setThemeMode(ThemeMode.system);
      expect(provider.themeMode, ThemeMode.system);
      expect(prefs.getString('theme_mode'), equals('system'));

      provider.dispose();
    });

    test('ThemeMode.system follows OS dark/light state while light/dark stay explicit', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      bool osIsDark = true;

      final provider = ThemeProvider(
        prefs,
        observeSystemChanges: false,
        systemDarkModeReader: () => osIsDark,
      );

      // Explicit light ignores dark OS
      await provider.setThemeMode(ThemeMode.light);
      expect(provider.isDarkMode, isFalse);

      // Explicit dark ignores light OS
      osIsDark = false;
      await provider.setThemeMode(ThemeMode.dark);
      expect(provider.isDarkMode, isTrue);

      // System follows OS changes dynamically
      await provider.setThemeMode(ThemeMode.system);
      expect(provider.isDarkMode, isFalse);
      osIsDark = true;
      expect(provider.isDarkMode, isTrue);

      provider.dispose();
    });

    test('custom accent color and system accent toggle work accurately', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final provider = ThemeProvider(prefs, observeSystemChanges: false);

      expect(provider.useSystemAccentColor, isTrue);

      await provider.setUseSystemAccentColor(false);
      await provider.setCustomAccentColor(Colors.red);

      expect(provider.useSystemAccentColor, isFalse);
      expect(provider.customAccentColor.toARGB32(), equals(Colors.red.toARGB32()));
      expect(provider.effectiveAccentColor.normal.toARGB32(), equals(Colors.red.toARGB32()));

      provider.dispose();
    });
  });

  group('WindowEffectManager', () {
    setUp(() {
      WindowEffectManager.resetForTesting();
    });

    tearDown(() {
      WindowEffectManager.resetForTesting();
    });

    test('updateTheme invokes native effect on dark/light switch and skips duplicate calls', () async {
      final calls = <(acrylic.WindowEffect, Color, bool)>[];
      WindowEffectManager.effectInvokerForTesting = (effect, color, dark) async {
        calls.add((effect, color, dark));
      };

      // Initial dark setup
      await WindowEffectManager.setEffect(acrylic.WindowEffect.mica, dark: true);
      expect(calls.length, equals(1));
      expect(calls.last.$3, isTrue);

      // Duplicate dark update should be skipped
      await WindowEffectManager.updateTheme(true);
      expect(calls.length, equals(1));

      // Switching to light MUST invoke setEffect with dark: false
      await WindowEffectManager.updateTheme(false);
      expect(calls.length, equals(2));
      expect(calls.last.$3, isFalse);

      // Forced re-sync (e.g. after Windows color change) MUST invoke setEffect even if same mode
      await WindowEffectManager.updateTheme(false, force: true);
      expect(calls.length, equals(3));
      expect(calls.last.$3, isFalse);

      // Solid fallback for Windows 10 uses proper light/dark colors
      await WindowEffectManager.setEffect(acrylic.WindowEffect.solid, dark: false);
      expect(calls.last.$1, equals(acrylic.WindowEffect.solid));
      expect(calls.last.$2, equals(const Color(0xFFF3F3F3)));
      expect(calls.last.$3, isFalse);
    });
  });
}
