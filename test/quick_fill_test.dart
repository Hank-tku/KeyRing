import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/models/password_item.dart';
import 'package:key_ring/models/secret_field.dart';
import 'package:key_ring/models/workspace.dart';
import 'package:key_ring/quick_fill/quick_fill_host.dart';
import 'package:key_ring/quick_fill/window_entry.dart';
import 'package:key_ring/services/app_lock_state.dart';
import 'package:key_ring/services/foreground_app_service.dart';
import 'package:key_ring/services/password_repository.dart';

class _Vault extends PasswordRepository {
  final selection = ValueNotifier(Workspace.defaultId);

  @override
  String get selectedWorkspaceId => selection.value;

  @override
  ValueListenable<String> get workspaceSelection => selection;

  @override
  Future<PasswordItem?> getByIdAsync(String id) async =>
      itemsNotifier.value.where((item) => item.id == id).firstOrNull;
}

void main() {
  testWidgets('quick fill is scoped to the selected workspace', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(460, 520);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const channel = MethodChannel('mixin.one/desktop_multi_window/channels');
    const requests = 'keyring.quickfill/requests';
    const codec = StandardMethodCodec();
    final selectedRequests = <Object?>[];
    final targetMethods = <String>[];
    final typedCredentials = <Object?>[];
    bool requirePanelFocusSucceeds = true;
    bool accessibilityGranted = true;
    bool openedAccessibilitySettings = false;
    final registered = <String>{};
    final messenger = tester.binding.defaultBinaryMessenger;

    Future<T?> deliver<T>(
      String channelName,
      String method, [
      Object? arguments,
    ]) async {
      if (!registered.contains(channelName)) {
        throw PlatformException(code: 'CHANNEL_UNREGISTERED');
      }
      T? result;
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(
          MethodCall('methodCall', {
            'channel': channelName,
            'method': method,
            'arguments': arguments,
          }),
        ),
        (data) => result = codec.decodeEnvelope(data!) as T?,
      );
      return result;
    }

    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final channelName = args['channel'] as String;
      switch (call.method) {
        case 'registerMethodHandler':
          registered.add(channelName);
          return null;
        case 'unregisterMethodHandler':
          registered.remove(channelName);
          return null;
        case 'invokeMethod':
          final method = args['method'] as String;
          if (channelName == 'keyring.quickfill/cmd' && method == 'refresh') {
            targetMethods.add(method);
          }
          if (channelName == requests && method == 'fill') {
            selectedRequests.add((args['arguments'] as Map)['id']);
          }
          if (channelName == requests && method == 'unlockApp') {
            selectedRequests.add(method);
            return false;
          }
          return deliver<Object>(channelName, method, args['arguments']);
      }
      throw MissingPluginException();
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('mixin.one/desktop_multi_window'),
      (call) async => call.method == 'createWindow' ? 'test-window' : null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('keyring/foreground'),
      (call) async {
        targetMethods.add(call.method);
        return switch (call.method) {
          'hidePanel' => call.arguments != true || requirePanelFocusSucceeds,
          'remember' || 'activate' || 'isTargetActive' => true,
          _ => null,
        };
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('keyring/keyboard'),
      (call) async {
        if (call.method == 'openAccessibilitySettings') {
          openedAccessibilitySettings = true;
          return true;
        }
        expect(call.method, 'typeCredentials');
        if (!accessibilityGranted) {
          throw PlatformException(code: 'accessibility_required');
        }
        typedCredentials.add(call.arguments);
        return true;
      },
    );

    final vault = _Vault();
    vault.access.initialize([]);
    vault.workspacesNotifier.value = [
      Workspace(id: Workspace.defaultId, name: '个人'),
      Workspace(id: 'work', name: '工作'),
    ];
    vault.itemsNotifier.value = [
      PasswordItem(
        id: 'personal-account',
        title: '个人账号',
        username: 'personal',
        password: 'synthetic-personal',
        workspaceId: Workspace.defaultId,
      ),
      PasswordItem(
        id: 'work-account',
        title: '工作账号',
        username: 'work',
        password: 'synthetic-work',
        workspaceId: 'work',
        customFields: [
          SecretField(
            id: 'second',
            label: '密码2',
            value: 'synthetic-second',
            type: SecretFieldType.password,
          ),
          SecretField(id: 'note', label: '备注字段', value: 'synthetic-note'),
        ],
      ),
    ];
    AppLockState.markUnlocked();
    final host = QuickFillHost(repository: vault, onFeedback: (_, _) {});
    await host.show();
    await tester.pumpWidget(const QuickFillWindowApp());
    await tester.pumpAndSettle();
    expect(find.text('个人账号'), findsOneWidget);
    expect(find.text('工作账号'), findsNothing);
    if (Platform.isMacOS) {
      expect(targetMethods, containsAllInOrder(['showPanel', 'refresh']));
    }

    vault.selection.value = 'work';
    await tester.pumpAndSettle();
    expect(find.text('个人账号'), findsNothing);
    expect(find.text('工作账号'), findsOneWidget);
    final titleBounds = tester.getRect(find.text('工作账号'));
    final accountBounds = tester.getRect(find.widgetWithText(TextButton, '账号'));
    expect(accountBounds.left, greaterThanOrEqualTo(titleBounds.right));
    expect(accountBounds.top, lessThan(titleBounds.bottom));

    final payload = jsonDecode(
      (await deliver<String>(requests, 'requestItems'))!,
    );
    expect(payload['items'].single.containsKey('password'), isFalse);
    expect(payload['items'].single['extraPasswords'], {'second': '密码2'});
    expect(jsonEncode(payload), isNot(contains('synthetic-second')));

    // A stale click from the previous workspace must never reach the keyboard.
    await deliver<void>(requests, 'fill', {
      'id': 'personal-account',
      'field': 'password',
    });
    await tester.pumpAndSettle();
    expect(targetMethods, isNot(contains('activate')));
    expect(typedCredentials, isEmpty);

    Future<void> finishFill() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    }

    if (Platform.isMacOS) {
      requirePanelFocusSucceeds = false;
      await tester.tap(find.text('工作账号'));
      await finishFill();
      expect(find.text('快速填充已失去焦点，请在目标输入框中重新按快捷键'), findsOneWidget);
      expect(targetMethods, isNot(contains('activate')));
      expect(typedCredentials, isEmpty);

      await host.toggle();
      await host.toggle();
      await tester.pumpAndSettle();
      requirePanelFocusSucceeds = true;
      accessibilityGranted = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await finishFill();
      expect(selectedRequests, ['work-account', 'work-account']);
      expect(openedAccessibilitySettings, isFalse);
      expect(find.textContaining('辅助功能'), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
      expect(find.textContaining('辅助功能'), findsOneWidget);

      await tester.tap(find.text('打开系统设置'));
      await tester.pumpAndSettle();
      expect(openedAccessibilitySettings, isTrue);
      expect(host.isVisible, isFalse);
      accessibilityGranted = true;
      await host.show();
      await tester.pumpAndSettle();
      expect(find.textContaining('辅助功能'), findsNothing);
    }

    await tester.tap(find.text('工作账号'));
    await finishFill();
    expect(
      selectedRequests,
      List<String>.filled(Platform.isMacOS ? 3 : 1, 'work-account'),
    );
    if (ForegroundAppService.isSupported) {
      expect(targetMethods, containsAllInOrder(['activate', 'isTargetActive']));
      expect(typedCredentials, [
        {'username': '', 'password': 'synthetic-work'},
      ]);
      expect(host.isVisible, isFalse);
      await host.show();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '账号'));
      await finishFill();
      expect(typedCredentials.last, {'username': '', 'password': 'work'});
      await host.show();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '密码2'));
      await finishFill();
      expect(typedCredentials.last, {
        'username': '',
        'password': 'synthetic-second',
      });
    } else {
      expect(typedCredentials, isEmpty);
    }

    AppLockState.markLocked();
    if (!host.isVisible) await host.show();
    await tester.pumpAndSettle();
    expect(find.text('工作账号'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(selectedRequests.last, 'unlockApp');

    await tester.pumpWidget(const SizedBox.shrink());
    await host.dispose();
    await vault.dispose();
    vault.selection.dispose();
  });
}
