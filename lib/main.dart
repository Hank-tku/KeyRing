import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'quick_fill/quick_fill_host.dart';
import 'quick_fill/window_entry.dart';
import 'screens/home_screen.dart';
import 'screens/lock_screen.dart';
import 'screens/settings_screen.dart';
import 'services/app_lock_state.dart';
import 'services/background_lock_controller.dart';
import 'services/desktop_window_settings.dart';
import 'services/global_hotkey_service.dart';
import 'services/migration_service.dart';
import 'services/password_repository.dart';
import 'utils/app_shortcuts.dart';
import 'utils/theme_config.dart';

Future<void> main(List<String> args) async {
  // desktop_multi_window 子窗口入口：独立 isolate，只跑快速填充面板。
  if (args.isNotEmpty && args.first == 'multi_window') {
    await runQuickFillWindow();
    return;
  }

  WidgetsFlutterBinding.ensureInitialized();

  // Initialize sqflite for desktop platforms
  if (!kIsWeb) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // 桌面端初始化窗口管理（全局热键唤起、关闭隐藏到菜单栏需要）。
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      await windowManager.ensureInitialized();
    }
  }

  final PasswordRepository repository = PasswordRepository();

  // 必须先于 init()：结构迁移（onUpgrade）发生前做整库备份。
  await MigrationService(repository: repository).prepareCompatibility();
  await repository.init();
  runApp(KeyRingApp(repository: repository));
}

class KeyRingApp extends StatefulWidget {
  const KeyRingApp({super.key, required this.repository});

  final PasswordRepository repository;

  @override
  State<KeyRingApp> createState() => _KeyRingAppState();
}

/// 桌面常驻模式（借鉴 1Password）：
/// - 菜单栏托盘常驻，关闭主窗口只是隐藏，不退出进程
/// - 系统级全局热键在任意应用中唤起「快速填充小面板」（独立窗口）
/// - 小面板选择密码后自动切回原应用并模拟键盘输入
class _KeyRingAppState extends State<KeyRingApp>
    with WindowListener, TrayListener, WidgetsBindingObserver {
  bool _unlocked = false;
  bool _autoAuthenticateOnLaunch = true;
  int _unlockRequest = 0;
  bool _mainWindowFocused = true;
  bool _panelVisible = false;
  static const _mainWindowChannel = MethodChannel('keyring/main_window');
  late final BackgroundLockController _backgroundLock;
  final ShortcutBus _shortcutBus = ShortcutBus();
  final GlobalHotkeyService _hotkeyService = GlobalHotkeyService();
  final DesktopWindowSettings _desktopWindowSettings = DesktopWindowSettings();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  QuickFillHost? _quickFillHost;
  late final Future<bool> _trayReady;
  Future<void> _windowAction = Future<void>.value();

  static bool get _isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  @override
  void initState() {
    super.initState();
    _unlocked = !AppLockState.isLocked;
    _backgroundLock = BackgroundLockController(onLock: AppLockState.markLocked);
    WidgetsBinding.instance.addObserver(this);
    AppLockState.listenable.addListener(_onLockChanged);
    if (!_isDesktop) return;

    windowManager.addListener(this);
    windowManager.isFocused().then((focused) {
      if (mounted) {
        _mainWindowFocused = focused;
        _updateForeground();
      }
    });
    // 点关闭按钮 = 隐藏到菜单栏（真正退出走托盘菜单）。
    windowManager.setPreventClose(true);

    TrayManager.instance.addListener(this);
    _trayReady = _initTray();
    if (Platform.isMacOS) {
      _mainWindowChannel.setMethodCallHandler((call) async {
        if (call.method == 'reopen') await _showMainWindow();
      });
    }

    _hotkeyService.init(onTriggered: _toggleQuickFill);
  }

  void _onLockChanged() {
    if (!mounted) return;
    setState(() {
      _unlocked = !AppLockState.isLocked;
      _autoAuthenticateOnLaunch = false;
    });
    if (_unlocked) _backgroundLock.didUnlock();
    if (AppLockState.isLocked) {
      _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
  }

  @override
  void dispose() {
    AppLockState.listenable.removeListener(_onLockChanged);
    WidgetsBinding.instance.removeObserver(this);
    _backgroundLock.dispose();
    if (_isDesktop) {
      windowManager.removeListener(this);
      TrayManager.instance.removeListener(this);
      TrayManager.instance.destroy();
      if (Platform.isMacOS) _mainWindowChannel.setMethodCallHandler(null);
    }
    _quickFillHost?.dispose();
    _hotkeyService.dispose();
    _shortcutBus.dispose();
    super.dispose();
  }

  /// 快速填充小窗宿主（首次使用时创建，需要 repository 与反馈通道）。
  ///
  /// 填充发生时用户在其它应用，反馈保持静默（不打断目标应用）；
  /// 失败信息走日志，后续可升级为系统通知。
  QuickFillHost _ensureQuickFillHost() {
    return _quickFillHost ??= QuickFillHost(
      repository: widget.repository,
      onVisibilityChanged: (visible) {
        _panelVisible = visible;
        _updateForeground();
      },
      onFeedback: (String message, bool success) {
        debugPrint('quick fill: $message');
      },
    );
  }

  Future<void> _toggleQuickFill() async {
    await _ensureQuickFillHost().toggle();
  }

  /// 托盘菜单（Clipy 式：功能入口 + 分隔 + 设置 + 退出）。
  ///
  /// 快速填充一项动态带上当前热键（每次弹出前重建，保证提示最新）。
  Menu _buildTrayMenu() {
    final bool mac = Platform.isMacOS;
    final String hotkey = GlobalHotkeyService.isSupported
        ? _hotkeyService.config.describe()
        : '';
    return Menu(
      items: <MenuItem>[
        MenuItem(key: 'show', label: '打开 KeyRing'),
        MenuItem(
          key: 'quick_fill',
          // macOS 的 NSMenu 中 tab 后的文字会右对齐显示，等效系统快捷键样式。
          label: mac && hotkey.isNotEmpty ? '快速填充…\t$hotkey' : '快速填充…',
        ),
        MenuItem(key: 'lock', label: '立即锁定'),
        MenuItem.separator(),
        MenuItem(key: 'settings', label: '设置…'),
        MenuItem.separator(),
        MenuItem(key: 'quit', label: '退出 KeyRing'),
      ],
    );
  }

  Future<bool> _initTray() async {
    try {
      await TrayManager.instance.setIcon('assets/tray/tray_icon.png');
      await TrayManager.instance.setToolTip('KeyRing');
      await TrayManager.instance.setContextMenu(_buildTrayMenu());
      return true;
    } catch (error) {
      debugPrint('KeyRing tray setup failed: $error');
      return false;
    }
  }

  /// 弹出托盘菜单（每次弹出前重建，热键等动态项保持最新）。
  Future<void> _popTrayMenu() async {
    try {
      await TrayManager.instance.setContextMenu(_buildTrayMenu());
    } catch (_) {
      // 重建失败时沿用旧菜单。
    }
    try {
      await TrayManager.instance.popUpContextMenu();
    } catch (_) {
      // 弹出失败不影响其它功能。
    }
  }

  // 原生关窗和菜单栏唤起共用队列，避免快速切换时覆盖 Dock 状态。
  Future<void> _runWindowAction(Future<void> Function() action) {
    return _windowAction = _windowAction.then((_) async {
      if (!mounted) return;
      try {
        await action();
      } catch (error) {
        debugPrint('KeyRing window action failed: $error');
      }
    });
  }

  Future<void> _showMainWindow() => _runWindowAction(() async {
    if (Platform.isMacOS && await windowManager.isSkipTaskbar()) {
      await windowManager.setSkipTaskbar(false);
    }
    await windowManager.show();
    await windowManager.restore();
    await windowManager.focus();
    if (mounted && AppLockState.isLocked) {
      setState(() {
        _autoAuthenticateOnLaunch = false;
        _unlockRequest++;
      });
    }
  });

  /// 托盘「设置…」：唤起主窗口并进入设置页。
  ///
  /// 锁定时不直接推设置页（避免叠在解锁页上方、绕过解锁流程），
  /// 只展示主窗口让用户先解锁。
  Future<void> _openSettings() async {
    await _showMainWindow();
    if (!mounted || AppLockState.isLocked) return;
    _navigatorKey.currentState?.push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(
          hotkeyService: _hotkeyService,
          repository: widget.repository,
        ),
      ),
    );
  }

  // ---- WindowListener：关闭按钮隐藏而非退出 ----

  @override
  void onWindowClose() {
    _mainWindowFocused = false;
    _updateForeground();
    _runWindowAction(() async {
      await windowManager.hide();
      if (Platform.isMacOS &&
          await _trayReady &&
          await _desktopWindowSettings.menuBarOnlyOnClose()) {
        await windowManager.setSkipTaskbar(true);
      }
    });
  }

  void _updateForeground() =>
      _backgroundLock.setForeground(_mainWindowFocused || _panelVisible);

  @override
  void onWindowFocus() {
    _mainWindowFocused = true;
    _updateForeground();
  }

  @override
  void onWindowBlur() {
    _mainWindowFocused = false;
    _updateForeground();
  }

  @override
  void onWindowMinimize() {
    _mainWindowFocused = false;
    _updateForeground();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isDesktop) {
      if (state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.detached) {
        _mainWindowFocused = false;
        _updateForeground();
      } else if (state == AppLifecycleState.resumed) {
        _backgroundLock.checkDeadline();
      }
    } else {
      // Inactive includes system authentication; it only starts the grace period.
      _backgroundLock.setForeground(state == AppLifecycleState.resumed);
    }
  }

  // ---- TrayListener：菜单栏交互 ----

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        _showMainWindow();
      case 'quick_fill':
        _toggleQuickFill();
      case 'lock':
        AppLockState.markLocked();
      case 'settings':
        _openSettings();
      case 'quit':
        windowManager.destroy();
    }
  }

  @override
  void onTrayIconMouseDown() {
    if (Platform.isMacOS) {
      // macOS 上 tray_manager 不会自动弹菜单（原生按钮 action 未接线，
      // 菜单仅在 popUpContextMenu 调用期间挂载），必须显式弹出。
      _popTrayMenu();
    } else {
      // Windows 左键直接打开主窗口，右键由系统弹菜单。
      _showMainWindow();
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    // macOS 右键同样弹出菜单；Windows 右键弹菜单（默认行为）。
    if (Platform.isMacOS) {
      _popTrayMenu();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'KeyRing',
      navigatorKey: _navigatorKey,
      theme: ThemeConfig.appTheme,
      builder: (BuildContext context, Widget? child) {
        // 应用级快捷键根节点：autofocus 的 Focus 让按键在未聚焦任何
        // 可交互控件时也能命中；TextField 等未消费的组合键会冒泡至此。
        return Container(
          decoration: const BoxDecoration(color: ThemeConfig.mainBgColor),
          child: Focus(
            autofocus: true,
            child: Shortcuts(
              shortcuts: buildAppShortcuts(_shortcutBus),
              child: Actions(
                actions: buildAppActions(),
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          ),
        );
      },
      home: _unlocked
          ? HomeScreen(
              repository: widget.repository,
              shortcutBus: _shortcutBus,
              hotkeyService: _hotkeyService,
            )
          : LoginScreen(
              autoAuthenticate: _autoAuthenticateOnLaunch,
              unlockRequest: _unlockRequest,
              onUnlocked: () {
                widget.repository.access.completeSystemAppUnlock();
              },
            ),
      // 定义命名路由表
      routes: {
        '/home': (context) => HomeScreen(
          repository: widget.repository,
          shortcutBus: _shortcutBus,
          hotkeyService: _hotkeyService,
        ),
      },
    );
  }
}
