import Carbon
import Cocoa
import desktop_multi_window
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var mainWindowChannel: FlutterMethodChannel?

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // 常驻菜单栏模式（借鉴 1Password）：关窗只是隐藏窗口（Flutter 侧
    // window_manager preventClose 会拦截），退出走托盘菜单。
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    QuickFillWindowStyler.install()
    if let controller = mainFlutterWindow?.contentViewController as? FlutterViewController {
      mainWindowChannel = FlutterMethodChannel(
        name: "keyring/main_window", binaryMessenger: controller.engine.binaryMessenger)
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldHandleReopen(
    _ sender: NSApplication, hasVisibleWindows flag: Bool
  ) -> Bool {
    guard let channel = mainWindowChannel else { return true }
    channel.invokeMethod("reopen", arguments: nil)
    return false
  }
}

/// A keyboard-capable panel that never activates or raises the main window.
final class QuickFillPanel: NSPanel, NSWindowDelegate {
  var eventChannel: FlutterMethodChannel?
  var authenticating = false
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  func windowDidResignKey(_ notification: Notification) {
    if !authenticating && isVisible { eventChannel?.invokeMethod("blur", arguments: nil) }
  }
}

enum QuickFillWindowStyler {
  static var panelWindow: QuickFillPanel?
  static func install() {
    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      guard let original = controller.view.window else { return }
      let panel = QuickFillPanel(
        contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      original.orderOut(nil)
      original.contentViewController = nil
      panel.contentViewController = controller
      panel.isReleasedWhenClosed = false
      panel.isFloatingPanel = true
      panel.becomesKeyOnlyIfNeeded = false
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.isOpaque = false
      panel.backgroundColor = .clear
      panel.hasShadow = true
      panel.hidesOnDeactivate = false
      panel.delegate = panel
      panel.eventChannel = FlutterMethodChannel(name: "keyring/quickfill_window",
        binaryMessenger: controller.engine.binaryMessenger)
      panelWindow = panel
      positionAtMouse(panel)
    }
  }

  /// 面板中心对齐鼠标光标，并夹在鼠标所在屏幕的可视区内。
  @discardableResult
  static func positionAtMouse(_ window: NSWindow?) -> Bool {
    guard let window = window else { return false }
    let mouse = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first { NSPointInRect(mouse, $0.frame) } ?? NSScreen.main
    guard let visible = screen?.visibleFrame else { return false }
    let size = window.frame.size
    var x = mouse.x - size.width / 2
    var y = mouse.y - size.height / 2
    x = min(max(x, visible.minX), visible.maxX - size.width)
    y = min(max(y, visible.minY), visible.maxY - size.height)
    window.setFrame(
      NSRect(x: x, y: y, width: size.width, height: size.height),
      display: false)
    return true
  }
}

/// `keyring/foreground` 平台通道：记录/恢复热键按下时的前台应用。
enum ForegroundAppChannel {
  private static var rememberedApp: NSRunningApplication?

  static var activeTargetPID: pid_t? {
    guard let app = rememberedApp, !app.isTerminated,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    else { return nil }
    return app.processIdentifier
  }

  static func register(with controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "keyring/foreground",
      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "remember":
        // 主窗口即将弹出小面板，此刻的前台应用就是填充目标。
        // 前台是 KeyRing 自己（或拿不到）：不记录，避免把密码填给自己。
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
          rememberedApp = nil
          result(false)
          return
        }
        rememberedApp = front
        result(true)
      case "activate":
        guard let app = rememberedApp, !app.isTerminated else {
          result(false)
          return
        }
        if activeTargetPID != nil {
          result(true)
          return
        }
        let ok: Bool
        if #available(macOS 14.0, *) {
          ok = app.activate()
        } else {
          ok = app.activate(options: [.activateIgnoringOtherApps])
        }
        result(ok)
      case "showPanel":
        guard let panel = QuickFillWindowStyler.panelWindow else {
          result(FlutterError(code: "panel_missing", message: "Quick fill panel unavailable", details: nil))
          return
        }
        QuickFillWindowStyler.positionAtMouse(panel)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        // Flutter's text-input responder takes focus after the panel is visible.
        result(nil)
      case "hidePanel":
        let panel = QuickFillWindowStyler.panelWindow
        let requireFocus = call.arguments as? Bool == true
        let dismissed = !requireFocus || panel?.isKeyWindow == true
        panel?.orderOut(nil)
        result(dismissed)
      case "panelAuthenticating":
        QuickFillWindowStyler.panelWindow?.authenticating = call.arguments as? Bool ?? false
        result(nil)
      case "isTargetActive":
        result(activeTargetPID != nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// `keyring/hotkeycheck` 平台通道：全局热键占用预检。
///
/// hotkey_manager 的 register 无条件返回成功（底层 Carbon 注册失败被吞），
/// 冲突检测必须自己做：RegisterEventHotKey 试注册后立即注销——系统级
/// 热键全局排他，注册失败即被其它应用占用。
enum HotkeyCheckChannel {
  static func register(with controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "keyring/hotkeycheck",
      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "isAvailable":
        guard let args = call.arguments as? [String: Any],
              let keyCode = args["keyCode"] as? Int,
              let modifierNames = args["modifiers"] as? [String]
        else {
          result(FlutterError(code: "bad_args", message: "need keyCode & modifiers", details: nil))
          return
        }
        var carbonModifiers: UInt32 = 0
        for name in modifierNames {
          switch name {
          case "meta": carbonModifiers |= UInt32(cmdKey)
          case "shift": carbonModifiers |= UInt32(shiftKey)
          case "alt": carbonModifiers |= UInt32(optionKey)
          case "control": carbonModifiers |= UInt32(controlKey)
          default: break // capsLock/fn 不参与探测
          }
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
          UInt32(keyCode),
          carbonModifiers,
          EventHotKeyID(signature: OSType(0x4B525247), id: 0),
          GetApplicationEventTarget(),
          0,
          &ref)
        if status != noErr {
          result(false)
          return
        }
        if let ref = ref {
          UnregisterEventHotKey(ref)
        }
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// `keyring/keyboard` 平台通道：模拟键盘输入（桌面快速填充）。
///
/// 用 CGEvent 逐字符注入：用户名 → Tab → 密码。
/// 需要「系统设置 > 隐私与安全性 > 辅助功能」授权。
enum KeyboardInjectChannel {
  static func register(with controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "keyring/keyboard",
      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "typeCredentials":
        guard let args = call.arguments as? [String: Any],
              let username = args["username"] as? String,
              let password = args["password"] as? String
        else {
          result(FlutterError(code: "bad_args", message: "missing username/password", details: nil))
          return
        }
        guard CGPreflightPostEventAccess() else {
          result(FlutterError(
            code: "accessibility_required", message: "Keyboard event access is required",
            details: nil))
          return
        }
        result(Self.typeCredentials(username: username, password: password))
      case "openAccessibilitySettings":
        let settings = URL(
          string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        result(settings.map { NSWorkspace.shared.open($0) } ?? false)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 逐段注入文本；CGEventKeyboardSetUnicodeString 每个事件最多 20 个 UTF-16 单元。
  private static func typeText(_ text: String, source: CGEventSource, pid: pid_t) -> Bool {
    let units = Array(text.utf16)
    var index = 0
    while index < units.count {
      var end = min(index + 20, units.count)
      if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
      let chunk = Array(units[index..<end])
      guard
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
      else { return false }
      chunk.withUnsafeBufferPointer { buf in
        down.keyboardSetUnicodeString(
          stringLength: chunk.count, unicodeString: buf.baseAddress)
        up.keyboardSetUnicodeString(
          stringLength: chunk.count, unicodeString: buf.baseAddress)
      }
      down.flags = []
      up.flags = []
      down.postToPid(pid)
      up.postToPid(pid)
      index = end
    }
    return true
  }

  private static func pressTab(source: CGEventSource, pid: pid_t) -> Bool {
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x30, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: 0x30, keyDown: false)
    else { return false }
    down.flags = []
    up.flags = []
    down.postToPid(pid)
    up.postToPid(pid)
    return true
  }

  private static func typeCredentials(username: String, password: String) -> Bool {
    guard let pid = ForegroundAppChannel.activeTargetPID,
          let source = CGEventSource(stateID: .privateState)
    else { return false }
    if !username.isEmpty {
      guard typeText(username, source: source, pid: pid) else { return false }
      if !password.isEmpty {
        usleep(80_000)
        guard ForegroundAppChannel.activeTargetPID == pid,
              pressTab(source: source, pid: pid)
        else { return false }
        usleep(80_000)
      }
    }
    return ForegroundAppChannel.activeTargetPID == pid &&
      typeText(password, source: source, pid: pid)
  }
}
