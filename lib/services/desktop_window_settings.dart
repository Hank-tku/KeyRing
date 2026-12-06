import 'package:shared_preferences/shared_preferences.dart';

class DesktopWindowSettings {
  static const String _menuBarOnlyKey = 'menu_bar_only_on_close';
  late final SharedPreferencesAsync _preferences = SharedPreferencesAsync();

  Future<bool> menuBarOnlyOnClose() async =>
      await _preferences.getBool(_menuBarOnlyKey) ?? true;

  Future<void> setMenuBarOnlyOnClose(bool value) =>
      _preferences.setBool(_menuBarOnlyKey, value);
}
