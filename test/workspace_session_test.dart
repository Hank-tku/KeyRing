import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/models/workspace.dart';
import 'package:key_ring/screens/home_screen.dart';
import 'package:key_ring/services/app_lock_state.dart';
import 'package:key_ring/services/background_lock_controller.dart';
import 'package:key_ring/services/password_repository.dart';
import 'package:key_ring/services/workspace_access_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Credentials implements WorkspaceCredentialStore {
  final records = <String, String>{};
  @override
  Future<String?> read(String id) async => records[id];
  @override
  Future<void> write(String id, String value) async => records[id] = value;
  @override
  Future<void> delete(String id) async => records.remove(id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory directory;
  late PasswordRepository repository;
  late _Credentials credentials;
  PasswordRepository createRepository() => PasswordRepository(
    dbPathOverride: '${directory.path}/test.db',
    credentialStore: credentials,
  );
  setUp(() async {
    AppLockState.markUnlocked();
    directory = Directory.systemTemp.createTempSync('keyring-session-test-');
    credentials = _Credentials();
    repository = createRepository();
    await repository.init();
    await repository.addWorkspace(Workspace(id: 'work', name: '工作'));
  });
  tearDown(() async {
    await repository.dispose();
    directory.deleteSync(recursive: true);
    AppLockState.markLocked();
  });

  test(
    'restarting restores selection but never persists password authorization',
    () async {
      await repository.access.setPassword('work', 'synthetic-password');
      await repository.access.verify('work', 'synthetic-password');
      await repository.selectWorkspace('work');
      await repository.dispose();
      repository = createRepository();
      await repository.init();
      expect(repository.selectedWorkspaceId, 'work');
      expect(repository.access.canAccess('work'), false);
    },
  );

  test(
    'denied or unknown selections do not overwrite the last workspace',
    () async {
      await repository.selectWorkspace('work');
      await repository.access.setPassword(
        Workspace.defaultId,
        'synthetic-password',
      );
      await expectLater(
        repository.selectWorkspace(Workspace.defaultId),
        throwsStateError,
      );
      await expectLater(
        repository.selectWorkspace('missing'),
        throwsStateError,
      );
      AppLockState.markLocked();
      await expectLater(repository.selectWorkspace('work'), throwsStateError);
      expect(repository.selectedWorkspaceId, 'work');
    },
  );

  test('deleting the selected workspace persists a valid fallback', () async {
    await repository.selectWorkspace('work');
    await repository.deleteWorkspace('work');
    expect(repository.selectedWorkspaceId, Workspace.defaultId);
    await repository.dispose();
    repository = createRepository();
    await repository.init();
    expect(repository.selectedWorkspaceId, Workspace.defaultId);
  });

  test(
    'existing v3 vault without preferences upgrades without resetting contents',
    () async {
      await repository.dispose();
      final db = await openDatabase('${directory.path}/test.db');
      await db.execute('DROP TABLE local_preferences');
      await db.close();
      repository = createRepository();
      await repository.init();
      expect(
        repository.workspacesNotifier.value.any((w) => w.id == 'work'),
        true,
      );
      await repository.selectWorkspace('work');
      await repository.dispose();
      repository = createRepository();
      await repository.init();
      expect(repository.selectedWorkspaceId, 'work');
    },
  );

  testWidgets(
    'switching requires the workspace password even with cached authorization',
    (tester) async {
      await tester.runAsync(
        () => repository.access.setPassword('work', 'synthetic-password'),
      );
      Future<void> showHome() async {
        await tester.pumpWidget(
          MaterialApp(home: HomeScreen(repository: repository)),
        );
        await tester.pumpAndSettle();
      }

      Future<void> choose(String id) async {
        await tester.tap(find.byTooltip('切换工作区'));
        await tester.pumpAndSettle();
        final target = find.byWidgetPredicate(
          (w) => w is PopupMenuItem<String> && w.value == id,
        );
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> submitPassword(String password) async {
        await tester.enterText(
          find.widgetWithText(TextField, '本机工作区密码'),
          password,
        );
        final unlock = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, '解锁'),
        );
        await tester.runAsync(unlock.onPressed! as Future<void> Function());
        await tester.pumpAndSettle();
      }

      String selected() => tester
          .widget<PopupMenuButton<String>>(
            find.byWidgetPredicate(
              (w) => w is PopupMenuButton<String> && w.tooltip == '切换工作区',
            ),
          )
          .initialValue!;

      Future<void> expectSelection(String id) async {
        // Let real SQLite work advance while pumping the resulting widget state.
        final elapsed = Stopwatch()..start();
        while (selected() != id &&
            elapsed.elapsed < const Duration(seconds: 5)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(repository.selectedWorkspaceId, id);
        expect(selected(), id);
      }

      await showHome();
      await choose('work');
      expect(find.text('本机工作区密码'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(selected(), Workspace.defaultId);
      expect(repository.selectedWorkspaceId, Workspace.defaultId);
      await choose('work');
      expect(find.byType(AlertDialog), findsOneWidget);
      await submitPassword('synthetic-password');
      await expectSelection('work');
      await choose(Workspace.defaultId);
      await expectSelection(Workspace.defaultId);
      expect(repository.access.canAccess('work'), true);
      await choose('work');
      expect(find.widgetWithText(TextField, '本机工作区密码'), findsOneWidget);
      await submitPassword('wrong-password');
      expect(find.text('密码不正确或验证已失效'), findsOneWidget);
      expect(repository.selectedWorkspaceId, Workspace.defaultId);
      await submitPassword('synthetic-password');
      expect(find.byType(AlertDialog), findsNothing);
      await expectSelection('work');
      await tester.pumpWidget(const SizedBox.shrink());
      await showHome();
      expect(selected(), 'work');
      expect(find.text('解锁工作区'), findsNothing);

      final background = BackgroundLockController(
        onLock: AppLockState.markLocked,
        now: tester.binding.clock.now,
      );
      addTearDown(background.dispose);
      background.setForeground(false);
      await tester.pump(const Duration(seconds: 119));
      expect(repository.access.canAccess('work'), true);
      await tester.pump(const Duration(seconds: 1));
      expect(AppLockState.isLocked, true);
      expect(repository.access.canAccess('work'), false);
      AppLockState.markUnlocked();
      await tester.pumpWidget(const SizedBox.shrink());
      await showHome();
      expect(selected(), 'work');
      expect(find.text('解锁工作区'), findsOneWidget);
      final unlockAgain = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '解锁工作区'))
          .onPressed!;
      unlockAgain();
      unlockAgain();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('home toolbar locks the app immediately', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(repository: repository)),
    );
    expect(AppLockState.isLocked, false);

    await tester.tap(find.byTooltip('立即锁定'));

    expect(AppLockState.isLocked, true);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
