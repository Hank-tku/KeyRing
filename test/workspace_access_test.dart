import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/services/app_lock_state.dart';
import 'package:key_ring/services/workspace_access_service.dart';

class MemoryCredentials implements WorkspaceCredentialStore {
  final Map<String, String> records = {};
  Completer<void>? readGate;
  bool dropWrites = false;
  @override
  Future<String?> read(String id) async {
    await readGate?.future;
    return records[id];
  }

  @override
  Future<void> write(String id, String value) async {
    if (!dropWrites) records[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    records.remove(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MemoryCredentials store;
  late WorkspaceAccessService access;
  late Set<String> flags;
  late DateTime now;
  bool systemResult = true;
  int systemCalls = 0;
  Completer<bool>? systemGate;
  bool failNextPersist = false;
  setUp(() {
    AppLockState.markUnlocked();
    store = MemoryCredentials();
    flags = {};
    systemResult = true;
    systemCalls = 0;
    systemGate = null;
    failNextPersist = false;
    now = DateTime.utc(2026);
    access = WorkspaceAccessService(
      store: store,
      iterations: 1,
      systemAuthenticate: () async {
        systemCalls++;
        return systemGate == null ? systemResult : systemGate!.future;
      },
      now: () => now,
      persistProtection: (id, enabled) async {
        if (enabled) {
          flags.add(id);
        } else {
          flags.remove(id);
        }
        if (failNextPersist) {
          failNextPersist = false;
          throw StateError('Synthetic failure after the DB flag was written');
        }
      },
    );
    access.initialize(flags);
  });
  tearDown(() => access.dispose());

  test('initial persistence failure restores the unprotected mode', () async {
    failNextPersist = true;
    await expectLater(access.setPassword('work', 'secret'), throwsStateError);
    expect(access.modeFor('work'), WorkspaceUnlockMode.none);
    expect(flags, isEmpty);
    expect(store.records, isEmpty);
    access.initialize(flags);
    await access.loadModes();
    expect(access.modeFor('work'), WorkspaceUnlockMode.none);
  });
  test(
    'failed password change restores the original verifier and mode',
    () async {
      await access.setPassword('work', 'original');
      failNextPersist = true;
      await expectLater(
        access.setPassword('work', 'replacement', oldPassword: 'original'),
        throwsStateError,
      );
      expect(flags, {'work'});
      expect(await access.verify('work', 'replacement'), false);
      expect(await access.verify('work', 'original'), true);
      access.initialize(flags);
      await access.loadModes();
      expect(await access.verify('work', 'original'), true);
    },
  );
  test(
    'failed mode switch restores the prior system or password mode',
    () async {
      await access.setSystemUnlock('work');
      failNextPersist = true;
      await expectLater(
        access.setPassword('work', 'newpass'),
        throwsStateError,
      );
      access.initialize(flags);
      await access.loadModes();
      expect(access.modeFor('work'), WorkspaceUnlockMode.system);
      expect(await access.verifySystem('work'), true);
      await access.setPassword('work', 'secret');
      failNextPersist = true;
      await expectLater(
        access.setSystemUnlock('work', oldPassword: 'secret'),
        throwsStateError,
      );
      expect(access.modeFor('work'), WorkspaceUnlockMode.password);
      expect(await access.verify('work', 'secret'), true);
    },
  );
  test('failed removal restores the persistent protection flag', () async {
    await access.setPassword('work', 'secret');
    failNextPersist = true;
    await expectLater(
      access.removePassword('work', 'secret'),
      throwsStateError,
    );
    expect(flags, {'work'});
    expect(access.canAccess('work'), false);
    access.initialize(flags);
    expect(await access.verify('work', 'secret'), true);
  });
  test('silently discarded writes are not reported as saved', () async {
    store.dropWrites = true;
    await expectLater(access.setPassword('work', 'secret'), throwsStateError);
    expect(flags, isEmpty);
    expect(access.modeFor('work'), WorkspaceUnlockMode.none);
  });
  test('locking while loading the previous credential cancels setup', () async {
    store.readGate = Completer<void>();
    final pending = access.setSystemUnlock('work');
    final rejected = expectLater(pending, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    AppLockState.markLocked();
    store.readGate!.complete();
    await rejected;
    expect(store.records, isEmpty);
    expect(flags, isEmpty);
  });

  test(
    'setup stores salted verifier, enters locked, survives restart',
    () async {
      await access.setPassword('work', ' secret ');
      expect(access.canAccess('work'), false);
      expect(access.canAccess('personal'), true);
      expect(flags, {'work'});
      expect(store.records['work'], isNot(contains('secret')));
      final record = jsonDecode(store.records['work']!) as Map;
      expect(base64Decode(record['salt'] as String), hasLength(32));
      expect(await access.verify('work', 'secret'), false);
      expect(await access.verify('work', ' secret '), true);
      access.initialize(flags);
      expect(access.canAccess('work'), false);
      expect(await access.verify('work', ' secret '), true);
    },
  );
  test(
    'five failures cool down, application locking does not reset attempts',
    () async {
      await access.setPassword('work', 'secret');
      for (int i = 0; i < 5; i++) {
        expect(await access.verify('work', 'wrong'), false);
      }
      expect(access.cooldownSeconds('work'), 30);
      AppLockState.markLocked();
      AppLockState.markUnlocked();
      expect(await access.verify('work', 'secret'), false);
      now = now.add(const Duration(seconds: 31));
      expect(await access.verify('work', 'secret'), true);
    },
  );
  test(
    'explicit workspace lock and application locking revoke authorization',
    () async {
      await access.setPassword('work', 'secret');
      await access.verify('work', 'secret');
      access.lock('work');
      expect(access.canAccess('work'), false);
      await access.verify('work', 'secret');
      AppLockState.markLocked();
      expect(access.canAccess('work'), false);
      expect(await access.verify('work', 'secret'), false);
    },
  );
  test(
    'application system authentication grants only system workspaces',
    () async {
      await access.setSystemUnlock('work');
      await access.setSystemUnlock('other-system');
      await access.setPassword('private', 'secret');
      AppLockState.markLocked();
      expect(access.canAccess('work'), false);
      final callsBeforeUnlock = systemCalls;
      access.completeSystemAppUnlock();
      expect(AppLockState.isLocked, false);
      expect(access.canAccess('work'), true);
      expect(access.canAccess('other-system'), true);
      expect(access.canAccess('private'), false);
      expect(systemCalls, callsBeforeUnlock);
      access.lock('work');
      expect(access.canAccess('work'), false);
      expect(access.canAccess('other-system'), true);
      AppLockState.markLocked();
      expect(access.canAccess('other-system'), false);
      // A plain unlock without a new OS proof cannot resurrect session grants.
      AppLockState.markUnlocked();
      expect(access.canAccess('other-system'), false);
    },
  );
  test(
    'cached system access does not bypass verification when changing policy',
    () async {
      await access.setSystemUnlock('work');
      access.completeSystemAppUnlock();
      systemResult = false;
      await expectLater(
        access.setPassword('work', 'new-secret'),
        throwsStateError,
      );
      expect(access.modeFor('work'), WorkspaceUnlockMode.system);
      systemResult = true;
      await access.setPassword('work', 'new-secret');
      expect(access.canAccess('work'), false);
      expect(await access.verify('work', 'new-secret'), true);
      access.initialize(flags);
      await access.loadModes();
      expect(access.canAccess('work'), false);
    },
  );
  test('late verification cannot unlock after application lock', () async {
    await access.setPassword('work', 'secret');
    store.readGate = Completer<void>();
    final verification = access.verify('work', 'secret');
    AppLockState.markLocked();
    AppLockState.markUnlocked();
    store.readGate!.complete();
    expect(await verification, false);
    expect(access.canAccess('work'), false);
  });
  test(
    'changing/disabling password requires old password even in unlocked session',
    () async {
      await access.setPassword('work', 'secret');
      await access.verify('work', 'secret');
      await expectLater(
        access.setPassword('work', 'newpass', oldPassword: 'wrong'),
        throwsStateError,
      );
      await expectLater(
        access.removePassword('work', 'wrong'),
        throwsStateError,
      );
      await access.setPassword('work', 'newpass', oldPassword: 'secret');
      expect(await access.verify('work', 'secret'), false);
      expect(await access.verify('work', 'newpass'), true);
      await access.removePassword('work', 'newpass');
      expect(access.canAccess('work'), true);
      expect(flags, isEmpty);
      expect(store.records, isEmpty);
    },
  );
  test('missing or malformed secure storage fails closed', () async {
    access.initialize({'work'});
    expect(await access.verify('work', 'secret'), false);
    store.records['work'] = 'invalid';
    expect(await access.verify('work', 'secret'), false);
    expect(access.canAccess('work'), false);
  });
  test(
    'system mode validates on setup and entry, survives reload without a password',
    () async {
      await access.setSystemUnlock('work');
      expect(systemCalls, 1);
      expect(access.canAccess('work'), false);
      expect(access.modeFor('work'), WorkspaceUnlockMode.system);
      expect(await access.verify('work', 'anything'), false);
      expect(await access.verifySystem('work'), true);
      expect(systemCalls, 2);
      access.initialize(flags);
      await access.loadModes();
      expect(access.modeFor('work'), WorkspaceUnlockMode.system);
      expect(access.canAccess('work'), false);
      expect(await access.verifySystem('work'), true);
    },
  );
  test(
    'cancelled or unavailable system authentication cannot enable or unlock',
    () async {
      systemResult = false;
      await expectLater(access.setSystemUnlock('work'), throwsStateError);
      expect(flags, isEmpty);
      systemResult = true;
      await access.setSystemUnlock('work');
      systemResult = false;
      expect(await access.verifySystem('work'), false);
      expect(access.canAccess('work'), false);
      await expectLater(access.removePassword('work', ''), throwsStateError);
      expect(access.isProtected('work'), true);
    },
  );
  test(
    'switching modes requires original credential and clears old password use',
    () async {
      await access.setPassword('work', 'custom');
      await expectLater(
        access.setSystemUnlock('work', oldPassword: 'wrong'),
        throwsStateError,
      );
      expect(systemCalls, 0);
      await access.setSystemUnlock('work', oldPassword: 'custom');
      expect(await access.verify('work', 'custom'), false);
      systemResult = false;
      await expectLater(
        access.setPassword('work', 'another'),
        throwsStateError,
      );
      systemResult = true;
      await access.setPassword('work', 'another');
      expect(access.modeFor('work'), WorkspaceUnlockMode.password);
      expect(await access.verifySystem('work'), false);
      expect(await access.verify('work', 'another'), true);
    },
  );
  test(
    'late system success cannot restore access after global lock or cancellation',
    () async {
      await access.setSystemUnlock('work');
      systemGate = Completer<bool>();
      final verification = access.verifySystem('work');
      AppLockState.markLocked();
      AppLockState.markUnlocked();
      systemGate!.complete(true);
      expect(await verification, false);
      expect(access.canAccess('work'), false);
      systemGate = null;
      expect(await access.verifySystem('work', isCurrent: () => false), false);
      expect(access.canAccess('work'), false);
    },
  );
  test('cancelled password dialog cannot grant authorization', () async {
    await access.setPassword('work', 'secret');
    store.readGate = Completer<void>();
    bool active = true;
    final pending = access.verify('work', 'secret', isCurrent: () => active);
    active = false;
    store.readGate!.complete();
    expect(await pending, false);
    expect(access.canAccess('work'), false);
  });
}
