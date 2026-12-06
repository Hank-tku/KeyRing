// The plugin selects keychain options using the host OS.
@Tags(['macos-keychain'])
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/services/workspace_access_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Map<String, String> protected;
  late Map<String, String> login;
  late List<String> operations;
  int? protectedReadError;
  int? protectedWriteError;
  int? loginError;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    protected = {};
    login = {};
    operations = [];
    protectedReadError = null;
    protectedWriteError = -34018;
    loginError = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map);
      final options = Map<String, dynamic>.from(args['options'] as Map);
      final useDP = options['useDataProtectionKeyChain'] != 'false';
      final records = useDP ? protected : login;
      final key = args['key'] as String;
      operations.add('${useDP ? 'protected' : 'login'}:${call.method}');
      final error = !useDP
          ? loginError
          : call.method == 'write'
          ? protectedWriteError
          : protectedReadError;
      if (error != null) {
        throw PlatformException(
          code: 'Unexpected security result code',
          details: error,
        );
      }
      switch (call.method) {
        case 'read':
          return records[key];
        case 'write':
          records[key] = args['value'] as String;
        case 'delete':
          records.remove(key);
        default:
          throw StateError('Unexpected operation: ${call.method}');
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'ad-hoc macOS write falls back and survives a new store instance',
    () async {
      final store = SecureWorkspaceCredentialStore();
      await store.write('work', 'synthetic-one');
      expect(protected, isEmpty);
      expect(login['workspace_password_v1_work'], 'synthetic-one');
      final restarted = SecureWorkspaceCredentialStore();
      expect(await restarted.read('work'), 'synthetic-one');
      operations.clear();
      await restarted.write('work', 'synthetic-two');
      expect(operations, isNot(contains('protected:write')));
      expect(await restarted.read('work'), 'synthetic-two');
      await restarted.delete('work');
      expect(await restarted.read('work'), isNull);
    },
  );
  test('missing entitlement while reading also uses login keychain', () async {
    protectedReadError = -34018;
    final store = SecureWorkspaceCredentialStore();
    await store.write('work', 'synthetic');
    expect(await store.read('work'), 'synthetic');
    await store.delete('work');
    expect(login, isEmpty);
  });
  test(
    'provisioned existing credentials retain their original backend',
    () async {
      protectedWriteError = null;
      protected['workspace_password_v1_work'] = 'old';
      final store = SecureWorkspaceCredentialStore();
      expect(await store.read('work'), 'old');
      await store.write('work', 'new');
      expect(protected['workspace_password_v1_work'], 'new');
      expect(operations, isNot(contains('login:write')));
    },
  );
  test(
    'failed update of an existing protected credential cannot fork it',
    () async {
      protected['workspace_password_v1_work'] = 'old';
      await expectLater(
        SecureWorkspaceCredentialStore().write('work', 'new'),
        throwsA(isA<PlatformException>()),
      );
      expect(login, isEmpty);
      expect(protected['workspace_password_v1_work'], 'old');
    },
  );
  test('locked or denied keychain never triggers a fallback', () async {
    protectedWriteError = -25308;
    await expectLater(
      SecureWorkspaceCredentialStore().write('work', 'synthetic'),
      throwsA(isA<PlatformException>()),
    );
    expect(login, isEmpty);
    expect(operations, isNot(contains('login:write')));
    protectedReadError = -128;
    operations.clear();
    await expectLater(
      SecureWorkspaceCredentialStore().read('work'),
      throwsA(isA<PlatformException>()),
    );
    expect(operations, ['protected:read']);
  });
  test(
    'login keychain errors are surfaced, never treated as success',
    () async {
      loginError = -25308;
      await expectLater(
        SecureWorkspaceCredentialStore().write('work', 'synthetic'),
        throwsA(isA<PlatformException>()),
      );
      expect(login, isEmpty);
    },
  );
  test(
    'delete clears both backends so stale records cannot reappear',
    () async {
      protected['workspace_password_v1_work'] = 'new';
      login['workspace_password_v1_work'] = 'old';
      await SecureWorkspaceCredentialStore().delete('work');
      expect(protected, isEmpty);
      expect(login, isEmpty);
    },
  );
  test('non-macOS retains standard secure storage without fallback', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await expectLater(
      SecureWorkspaceCredentialStore().write('work', 'synthetic'),
      throwsA(isA<PlatformException>()),
    );
    expect(operations, ['protected:write']);
  });
}
