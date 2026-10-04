import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/models/workspace.dart';
import 'package:key_ring/screens/workspace_password_screen.dart';
import 'package:key_ring/services/app_lock_state.dart';
import 'package:key_ring/services/password_repository.dart';
import 'package:key_ring/services/workspace_access_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Credentials implements WorkspaceCredentialStore {
  final records = <String, String>{};
  bool dropWrites = false;
  @override
  Future<String?> read(String id) async => records[id];
  @override
  Future<void> write(String id, String value) async {
    if (!dropWrites) records[id] = value;
  }

  @override
  Future<void> delete(String id) async => records.remove(id);
}

void main() {
  Future<void> save(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      find.widgetWithText(FilledButton, '保存验证方式'),
      200,
      scrollable: find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      ),
    );
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存验证方式'),
    );
    await tester.runAsync(button.onPressed! as Future<void> Function());
    await tester.pumpAndSettle();
  }

  for (final failSave in [false, true]) {
    testWidgets(
      failSave
          ? 'failed native write stays on screen with unchanged protection'
          : 'settings create and change the password; wrong old password is explained',
      (tester) async {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        AppLockState.markUnlocked();
        final dir = Directory.systemTemp.createTempSync(
          'workspace-settings-test',
        );
        final credentials = _Credentials();
        final repository = PasswordRepository(
          dbPathOverride: '${dir.path}/test.db',
          credentialStore: credentials,
        );
        await tester.runAsync(repository.init);
        addTearDown(() async {
          await tester.runAsync(repository.dispose);
          dir.deleteSync(recursive: true);
        });
        final workspace = repository.workspacesNotifier.value.firstWhere(
          (w) => w.id == Workspace.defaultId,
        );
        Future<void> open() async {
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => WorkspacePasswordScreen(
                        repository: repository,
                        workspace: workspace,
                      ),
                    ),
                  ),
                  child: const Text('打开设置'),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开设置'));
          await tester.pumpAndSettle();
        }

        await open();
        await tester.tap(find.text('自定义密码'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, '新密码（至少 6 个字符）'),
          'original-password',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '再次输入新密码'),
          'original-password',
        );
        credentials.dropWrites = failSave;
        await save(tester);
        if (failSave) {
          expect(find.text('未能保存验证设置，原设置已恢复。请稍后重试。'), findsOneWidget);
          expect(
            repository.access.modeFor(workspace.id),
            WorkspaceUnlockMode.none,
          );
          expect(credentials.records, isEmpty);
          return;
        }
        expect(find.text('打开设置'), findsOneWidget);
        expect(
          repository.access.modeFor(workspace.id),
          WorkspaceUnlockMode.password,
        );
        await tester.tap(find.text('打开设置'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, '当前工作区密码'),
          'wrong',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '新密码（至少 6 个字符）'),
          'replacement-password',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '再次输入新密码'),
          'replacement-password',
        );
        await save(tester);
        expect(find.text('原密码不正确或暂时无法验证'), findsOneWidget);
        await tester.enterText(
          find.widgetWithText(TextField, '当前工作区密码'),
          'original-password',
        );
        await save(tester);
        expect(find.text('打开设置'), findsOneWidget);
        final valid = await tester.runAsync(
          () => repository.access.verify(workspace.id, 'replacement-password'),
        );
        expect(valid, true);
        final old = await tester.runAsync(
          () => repository.access.verify(workspace.id, 'original-password'),
        );
        expect(old, false);
      },
    );
  }
}
