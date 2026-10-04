// Native macOS regression smoke test. Uses only a new synthetic Keychain item.
// Build: flutter build macos --release -t tool/workspace_access_smoke.dart
// Run a copy with an isolated bundle identifier; never install this test entry.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:key_ring/services/app_lock_state.dart';
import 'package:key_ring/services/workspace_access_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('KeyRing 合成凭据验证中'))),
    ),
  );
  final id = 'synthetic-smoke-${DateTime.now().microsecondsSinceEpoch}';
  final store = SecureWorkspaceCredentialStore();
  final flags = <String>{};
  final steps = <String>[];
  WorkspaceAccessService createAccess() => WorkspaceAccessService(
    store: store,
    // Exercise native credential persistence; do not prompt for user biometrics.
    systemAuthenticate: () async => true,
    persistProtection: (id, value) async {
      if (value) {
        flags.add(id);
      } else {
        flags.remove(id);
      }
    },
  )..initialize(flags);
  var access = createAccess();
  void check(bool condition, String name) {
    if (!condition) throw StateError('Failed: $name');
    steps.add(name);
  }

  var status = 0;
  try {
    AppLockState.markUnlocked();
    await access.setPassword(id, 'Synthetic-first-password');
    check(!access.canAccess(id), 'new password starts locked');
    check(!await access.verify(id, 'wrong'), 'wrong password rejected');
    check(
      await access.verify(id, 'Synthetic-first-password'),
      'password reads from native Keychain',
    );
    await access.setPassword(
      id,
      'Synthetic-next-password',
      oldPassword: 'Synthetic-first-password',
    );
    check(
      !await access.verify(id, 'Synthetic-first-password'),
      'old password rejected after change',
    );
    check(
      await access.verify(id, 'Synthetic-next-password'),
      'new password accepted',
    );
    access.dispose();
    access = createAccess();
    await access.loadModes();
    check(
      await access.verify(id, 'Synthetic-next-password'),
      'new service reloads native credential',
    );
    await access.setSystemUnlock(id, oldPassword: 'Synthetic-next-password');
    access.dispose();
    access = createAccess();
    await access.loadModes();
    check(
      access.modeFor(id) == WorkspaceUnlockMode.system,
      'system mode persists across reload',
    );
    await access.setPassword(id, 'Synthetic-final-password');
    check(
      await access.verify(id, 'Synthetic-final-password'),
      'system mode changes back to password',
    );
    await access.removePassword(id, 'Synthetic-final-password');
    check(
      await store.read(id) == null,
      'removed credential is absent from both Keychains',
    );
    check(access.modeFor(id) == WorkspaceUnlockMode.none, 'protection removed');
  } catch (error) {
    status = 1;
    // No credential values are included in this report.
    steps.add('FAIL: ${error.runtimeType}');
  } finally {
    access.dispose();
    try {
      await store.delete(id);
    } catch (_) {
      status = 1;
      steps.add('cleanup failed');
    }
  }
  // ignore: avoid_print
  print(
    'KEYRING_WORKSPACE_SMOKE ${jsonEncode({'passed': status == 0, 'checks': steps, 'systemAuthentication': 'simulated; native Keychain is real'})}',
  );
  exit(status);
}
