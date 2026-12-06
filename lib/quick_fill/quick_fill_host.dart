import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';
import '../models/secret_field.dart';
import '../screens/auth_service.dart';
import '../services/app_lock_state.dart';
import '../services/foreground_app_service.dart';
import '../services/keyboard_inject_service.dart';
import '../services/password_repository.dart';
import '../services/workspace_access_service.dart';

/// Main-isolate host. Only the dedicated panel is shown. Password values stay in
/// this isolate; every fill rechecks application and workspace authorization.
class QuickFillHost {
  QuickFillHost({
    required this.repository,
    required this.onFeedback,
    this.onVisibilityChanged,
  }) {
    AppLockState.listenable.addListener(_accessChanged);
    repository.access.addListener(_accessChanged);
    repository.workspaceSelection.addListener(_accessChanged);
  }
  final PasswordRepository repository;
  final void Function(bool)? onVisibilityChanged;
  final void Function(String, bool) onFeedback;
  static const _cmdChannel = WindowMethodChannel(
    'keyring.quickfill/cmd',
    mode: ChannelMode.unidirectional,
  );
  static const _requestChannel = WindowMethodChannel(
    'keyring.quickfill/requests',
    mode: ChannelMode.unidirectional,
  );
  WindowController? _window;
  bool _visible = false;
  bool _filling = false;
  bool _opening = false;
  bool _authenticating = false;
  bool _hasTarget = false;
  int _session = 0;
  bool get isVisible => _visible;

  void _accessChanged() {
    if (_visible) unawaited(_push('refresh'));
  }

  Future<void> toggle() async {
    if (_opening || _authenticating || _filling) return;
    if (_visible) {
      await hide(restoreTarget: true);
    } else {
      await show();
    }
  }

  Future<void> _showPanel() async {
    if (Platform.isMacOS) {
      await ForegroundAppService.showPanel();
    } else {
      await _window?.show();
    }
  }

  Future<void> show() async {
    if (_opening) return;
    _opening = true;
    _session++;
    try {
      _hasTarget = await ForegroundAppService.remember();
      if (_window == null) {
        await _requestChannel.setMethodCallHandler(_onWindowCall);
        _window = await WindowController.create(
          const WindowConfiguration(
            arguments: 'quick_fill',
            hiddenAtLaunch: true,
          ),
        );
      }
      _visible = true;
      onVisibilityChanged?.call(true);
      await _showPanel();
      await _push('refresh', {'clearFeedback': true});
    } catch (_) {
      _visible = false;
      onVisibilityChanged?.call(false);
      rethrow;
    } finally {
      _opening = false;
    }
  }

  Future<bool> hide({
    bool restoreTarget = false,
    bool requirePanelFocus = false,
  }) async {
    _session++;
    _visible = false;
    onVisibilityChanged?.call(false);
    bool dismissed = true;
    if (Platform.isMacOS) {
      dismissed = await ForegroundAppService.hidePanel(
        requireFocus: requirePanelFocus,
      );
    } else {
      await _window?.hide();
    }
    if (restoreTarget && _hasTarget) await ForegroundAppService.activate();
    return dismissed;
  }

  Future<void> dispose() async {
    AppLockState.listenable.removeListener(_accessChanged);
    repository.access.removeListener(_accessChanged);
    repository.workspaceSelection.removeListener(_accessChanged);
    if (_window != null) await hide();
    await _requestChannel.setMethodCallHandler(null);
  }

  Future<void> _push(String method, [dynamic args]) async {
    try {
      await _cmdChannel.invokeMethod<dynamic>(method, args);
    } catch (_) {}
  }

  Future<dynamic> _onWindowCall(MethodCall call) async {
    switch (call.method) {
      case 'requestItems':
        final locked = AppLockState.isLocked || (!_visible && !_opening);
        final workspaceId = repository.selectedWorkspaceId;
        final workspace = repository.workspacesNotifier.value
            .where((workspace) => workspace.id == workspaceId)
            .firstOrNull;
        final canAccess =
            !locked &&
            workspace != null &&
            repository.access.canAccess(workspaceId);
        return jsonEncode({
          'locked': locked,
          'workspaceName': locked ? null : workspace?.name,
          'lockedWorkspace': !locked && !canAccess && workspace != null
              ? {
                  'id': workspace.id,
                  'name': workspace.name,
                  'mode': repository.access.modeFor(workspaceId).name,
                }
              : null,
          'items': canAccess
              ? [
                  for (final item in repository.itemsNotifier.value)
                    if (item.workspaceId == workspaceId)
                      {
                        'id': item.id,
                        'title': item.title,
                        'username': item.username,
                        'hasPassword': item.password.isNotEmpty,
                        'extraPasswords': {
                          for (final field in item.customFields)
                            if (field.type == SecretFieldType.password &&
                                field.value.isNotEmpty)
                              field.id: field.label,
                        },
                        'url': item.url ?? '',
                      },
                ]
              : [],
        });
      case 'unlockApp':
        if (!AppLockState.isLocked || !_visible || _authenticating) {
          return false;
        }
        _authenticating = true;
        final session = _session;
        final generation = repository.access.generation;
        try {
          await ForegroundAppService.setPanelAuthenticating(true);
          final ok = await AuthService().authenticateWithSystemPassword();
          if (ok &&
              session == _session &&
              generation == repository.access.generation &&
              _visible) {
            repository.access.completeSystemAppUnlock();
          }
          if (_visible) await _showPanel();
          return !AppLockState.isLocked;
        } finally {
          _authenticating = false;
          await ForegroundAppService.setPanelAuthenticating(false);
        }
      case 'unlockWorkspace':
        if (AppLockState.isLocked || !_visible) return false;
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final session = _session;
        final id = args['id'] as String;
        if (id != repository.selectedWorkspaceId) return false;
        final isSystem =
            repository.access.modeFor(id) == WorkspaceUnlockMode.system;
        bool current() =>
            session == _session &&
            _visible &&
            !AppLockState.isLocked &&
            id == repository.selectedWorkspaceId;
        if (isSystem) {
          _authenticating = true;
          await ForegroundAppService.setPanelAuthenticating(true);
        }
        try {
          return isSystem
              ? await repository.access.verifySystem(id, isCurrent: current)
              : await repository.access.verify(
                  id,
                  args['password'] as String? ?? '',
                  isCurrent: current,
                );
        } finally {
          if (isSystem) {
            if (_visible) await _showPanel();
            _authenticating = false;
            await ForegroundAppService.setPanelAuthenticating(false);
          }
        }
      case 'cancelWorkspaceUnlock':
        if (_visible && call.arguments == repository.selectedWorkspaceId) {
          repository.access.lock(repository.selectedWorkspaceId);
        }
        return null;
      case 'fill':
        final args = call.arguments;
        if (args is Map &&
            args['id'] is String &&
            args['field'] is String &&
            _visible &&
            !_filling &&
            !_authenticating) {
          unawaited(_fill(args['id'] as String, args['field'] as String));
        }
        return null;
      case 'openAccessibilitySettings':
        if (!_visible) return false;
        final opened = await KeyboardInjectService.openAccessibilitySettings();
        if (opened && _visible) await hide();
        return opened;
      case 'panelHidden':
        if (_visible && !_authenticating) {
          await hide(restoreTarget: call.arguments == true);
        }
        return null;
      default:
        return null;
    }
  }

  Future<void> _notifyPanelError(
    String message, {
    bool accessibilityRequired = false,
  }) async {
    _visible = true;
    onVisibilityChanged?.call(true);
    await _showPanel();
    await _push('refresh');
    await _push('feedback', {
      'message': message,
      'accessibilityRequired': accessibilityRequired,
    });
  }

  Future<void> _fill(String id, String field) async {
    _filling = true;
    final generation = repository.access.generation;
    final workspaceId = repository.selectedWorkspaceId;
    var session = _session;
    bool current() =>
        session == _session &&
        generation == repository.access.generation &&
        !AppLockState.isLocked &&
        workspaceId == repository.selectedWorkspaceId &&
        repository.access.canAccess(workspaceId);
    try {
      final item = await repository.getByIdAsync(id);
      if (!current() || item == null || item.workspaceId != workspaceId) {
        if (_visible) {
          await _push('feedback', {'message': '请从当前工作区选择可用账号'});
        }
        return;
      }
      final value = switch (field) {
        'username' => item.username,
        'password' => item.password,
        _ when field.startsWith('extra:') =>
          item.customFields
              .where(
                (entry) =>
                    entry.type == SecretFieldType.password &&
                    entry.id == field.substring(6),
              )
              .firstOrNull
              ?.value,
        _ => null,
      };
      if (value == null || value.isEmpty) {
        await _push('feedback', {'message': '所选字段为空或已删除'});
        return;
      }
      const targetError = '无法返回目标输入框，请在输入框中重新按快捷键';
      if (!_hasTarget) {
        await _push('feedback', {'message': targetError});
        return;
      }
      session++;
      final dismissed = await hide(requirePanelFocus: true);
      if (!current()) return;
      if (!dismissed) {
        _hasTarget = false;
        await _notifyPanelError('快速填充已失去焦点，请在目标输入框中重新按快捷键');
        return;
      }
      final targetReady = await ForegroundAppService.activate();
      // Let the original app regain keyboard focus after the panel closes.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final targetActive =
          targetReady && await ForegroundAppService.isTargetActive();
      if (!current()) return;
      if (!targetActive) {
        _hasTarget = false;
        await _notifyPanelError(targetError);
        return;
      }
      final result = await KeyboardInjectService.typeCredentials(
        username: '',
        password: value,
      );
      final filled = result == KeyboardFillResult.filled;
      onFeedback(filled ? '已填充' : '填充失败', filled);
      if (!filled && current()) {
        if (result == KeyboardFillResult.accessibilityRequired) {
          await _notifyPanelError(
            '请在系统设置的「隐私与安全性 → 辅助功能」中启用 KeyRing',
            accessibilityRequired: true,
          );
        } else {
          await _notifyPanelError('填充失败，请检查目标输入框');
        }
      }
    } catch (_) {
      if (current()) await _notifyPanelError('填充失败，请重新选择目标输入框');
    } finally {
      _filling = false;
    }
  }
}
