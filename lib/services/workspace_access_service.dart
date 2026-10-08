import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'app_lock_state.dart';
import '../screens/auth_service.dart';

enum WorkspaceUnlockMode { none, system, password }

abstract class WorkspaceCredentialStore {
  Future<String?> read(String id);
  Future<void> write(String id, String value);
  Future<void> delete(String id);
}

class SecureWorkspaceCredentialStore implements WorkspaceCredentialStore {
  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  static const _loginKeychain = MacOsOptions(useDataProtectionKeyChain: false);
  bool get _isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  String _key(String id) => 'workspace_password_v1_$id';

  // Ad-hoc macOS builds have no provisioned access group for the data
  // protection keychain. The login keychain still provides OS-protected
  // storage. Only the missing-entitlement error permits this fallback.
  bool _missingEntitlement(PlatformException error) =>
      error.details == -34018 || error.code == '-34018';

  Future<String?> _readDataProtection(String key) async {
    try {
      return await _storage.read(key: key);
    } on PlatformException catch (error) {
      if (!_missingEntitlement(error)) rethrow;
      return null;
    }
  }

  @override
  Future<String?> read(String id) async {
    final key = _key(id);
    if (!_isMacOS) return _storage.read(key: key);
    // Preserve credentials written by provisioned/signed older builds.
    return await _readDataProtection(key) ??
        await _storage.read(key: key, mOptions: _loginKeychain);
  }

  @override
  Future<void> write(String id, String value) async {
    final key = _key(id);
    if (!_isMacOS) return _storage.write(key: key, value: value);
    final existing = await _readDataProtection(key);
    if (existing == null &&
        await _storage.read(key: key, mOptions: _loginKeychain) != null) {
      // Keep using the backend that already owns this credential.
      await _storage.write(key: key, value: value, mOptions: _loginKeychain);
      return;
    }
    try {
      await _storage.write(key: key, value: value);
    } on PlatformException catch (error) {
      if (existing != null || !_missingEntitlement(error)) rethrow;
      await _storage.write(key: key, value: value, mOptions: _loginKeychain);
    }
  }

  @override
  Future<void> delete(String id) async {
    final key = _key(id);
    if (!_isMacOS) return _storage.delete(key: key);
    try {
      await _storage.delete(key: key);
    } on PlatformException catch (error) {
      if (!_missingEntitlement(error)) rethrow;
    }
    await _storage.delete(key: key, mOptions: _loginKeychain);
  }
}

Future<List<int>> _derive(Map<String, dynamic> args) async {
  final key =
      await Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: args['iterations'] as int,
        bits: 256,
      ).deriveKeyFromPassword(
        password: args['password'] as String,
        nonce: List<int>.from(args['salt'] as List),
      );
  return key.extractBytes();
}

/// Device-local access control. The database flag is also read by native
/// autofill; credentials never enter workspace serialization or LAN payloads.
class WorkspaceAccessService extends ChangeNotifier {
  WorkspaceAccessService({
    required this.persistProtection,
    WorkspaceCredentialStore? store,
    this.iterations = 600000,
    DateTime Function()? now,
    Future<bool> Function()? systemAuthenticate,
  }) : _store = store ?? SecureWorkspaceCredentialStore(),
       _now = now ?? DateTime.now,
       _systemAuthenticate =
           systemAuthenticate ??
           (() => AuthService().authenticateWithSystemPassword(
             reason: '请验证身份以访问此工作区',
           )) {
    AppLockState.listenable.addListener(_onAppLock);
  }

  final Future<void> Function(String, bool) persistProtection;
  final WorkspaceCredentialStore _store;
  final int iterations;
  final DateTime Function() _now;
  final Future<bool> Function() _systemAuthenticate;
  final Set<String> _systemProtected = {};
  final Set<String> _protected = {};
  final Set<String> _authorized = {};
  final Map<String, int> _failures = {};
  final Map<String, DateTime> _blockedUntil = {};
  final Set<String> _busy = {};
  int _generation = 0;
  bool _ready = false;

  void initialize(Iterable<String> protectedIds) {
    _protected
      ..clear()
      ..addAll(protectedIds);
    _systemProtected.clear();
    _ready = true;
    lockAll();
  }

  WorkspaceUnlockMode modeFor(String id) => !isProtected(id)
      ? WorkspaceUnlockMode.none
      : _systemProtected.contains(id)
      ? WorkspaceUnlockMode.system
      : WorkspaceUnlockMode.password;

  /// Missing/corrupt credentials retain the password gate and fail closed.
  Future<void> loadModes() async {
    for (final id in _protected.toList()) {
      try {
        final raw = await _store.read(id);
        if (raw != null) {
          final record = jsonDecode(raw) as Map;
          if (record['version'] == 1 && record['mode'] == 'system') {
            _systemProtected.add(id);
          }
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  bool isProtected(String id) => _protected.contains(id);
  bool canAccess(String id) =>
      _ready && (!isProtected(id) || _authorized.contains(id));
  Set<String> get protectedIds => Set.unmodifiable(_protected);
  int get generation => _generation;

  int cooldownSeconds(String id) {
    final remaining = _blockedUntil[id]?.difference(_now()).inMilliseconds ?? 0;
    return remaining > 0 ? (remaining / 1000).ceil() : 0;
  }

  void _onAppLock() {
    if (AppLockState.isLocked) lockAll();
  }

  /// Only call after successful OS authentication at an application entry point.
  /// Reuse that proof for existing system-protected workspaces in this session.
  /// Custom passwords still require their own verification; nothing is persisted.
  void completeSystemAppUnlock() {
    if (!_ready) return;
    AppLockState.markUnlocked();
    _authorized.addAll(_systemProtected);
    notifyListeners();
  }

  void lockAll() {
    _generation++;
    _authorized.clear();
    notifyListeners();
  }

  void lock(String id) {
    _generation++;
    _authorized.remove(id);
    notifyListeners();
  }

  Future<bool> verify(
    String id,
    String password, {
    bool Function()? isCurrent,
  }) async {
    if (!_ready || AppLockState.isLocked) return false;
    if (!isProtected(id)) return true;
    if (modeFor(id) != WorkspaceUnlockMode.password) return false;
    if (cooldownSeconds(id) > 0 || !_busy.add(id)) return false;
    final generation = _generation;
    try {
      final raw = await _store.read(id);
      if (raw == null) return false; // Missing Keychain entry never unlocks.
      final record = jsonDecode(raw) as Map<String, dynamic>;
      final rounds = record['iterations'] as int;
      if (record['version'] != 1 || rounds < 1 || rounds > 2000000) {
        return false;
      }
      final calculated = await compute(_derive, <String, dynamic>{
        'password': password,
        'salt': base64Decode(record['salt'] as String),
        'iterations': rounds,
      });
      final expected = base64Decode(record['hash'] as String);
      int difference = expected.length ^ calculated.length;
      for (int i = 0; i < calculated.length; i++) {
        difference |= calculated[i] ^ (i < expected.length ? expected[i] : 0);
      }
      if (generation != _generation ||
          AppLockState.isLocked ||
          isCurrent?.call() == false) {
        return false;
      }
      if (difference == 0) {
        _failures.remove(id);
        _blockedUntil.remove(id);
        _authorized.add(id);
        notifyListeners();
        return true;
      }
      final failures = (_failures[id] ?? 0) + 1;
      _failures[id] = failures;
      if (failures >= 5) {
        _blockedUntil[id] = _now().add(const Duration(seconds: 30));
        _failures[id] = 0;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      _busy.remove(id);
    }
  }

  Future<bool> verifySystem(String id, {bool Function()? isCurrent}) async {
    if (!_ready ||
        AppLockState.isLocked ||
        modeFor(id) != WorkspaceUnlockMode.system ||
        !_busy.add(id)) {
      return false;
    }
    final generation = _generation;
    try {
      final ok = await _systemAuthenticate();
      if (!ok ||
          generation != _generation ||
          AppLockState.isLocked ||
          isCurrent?.call() == false) {
        return false;
      }
      _authorized.add(id);
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      _busy.remove(id);
    }
  }

  Future<bool> _verifyCurrent(String id, String? oldPassword) async {
    switch (modeFor(id)) {
      case WorkspaceUnlockMode.none:
        return true;
      case WorkspaceUnlockMode.system:
        return verifySystem(id);
      case WorkspaceUnlockMode.password:
        return oldPassword != null && await verify(id, oldPassword);
    }
  }

  Future<void> setSystemUnlock(String id, {String? oldPassword}) async {
    if (!_ready || AppLockState.isLocked) throw StateError('请先解锁应用');
    final wasSystem = modeFor(id) == WorkspaceUnlockMode.system;
    if (!await _verifyCurrent(id, oldPassword)) throw StateError('未通过当前验证');
    if (!_busy.add(id)) throw StateError('正在验证，请稍后重试');
    final generation = _generation;
    try {
      // Enabling the mode must prove that system authentication is usable.
      if (!wasSystem && !await _systemAuthenticate()) {
        throw StateError('系统验证未完成');
      }
      if (generation != _generation || AppLockState.isLocked) {
        throw StateError('验证已失效');
      }
      await _saveCredential(
        id,
        jsonEncode({'version': 1, 'mode': 'system'}),
        WorkspaceUnlockMode.system,
      );
    } finally {
      _busy.remove(id);
    }
  }

  Future<void> setPassword(
    String id,
    String password, {
    String? oldPassword,
  }) async {
    if (password.length < 6) throw StateError('密码至少需要 6 个字符');
    if (!await _verifyCurrent(id, oldPassword)) {
      throw StateError('原密码不正确或暂时无法验证');
    }
    if (AppLockState.isLocked || !_busy.add(id)) throw StateError('请先解锁应用');
    final generation = _generation;
    try {
      final random = Random.secure();
      final salt = List<int>.generate(32, (_) => random.nextInt(256));
      final hash = await compute(_derive, <String, dynamic>{
        'password': password,
        'salt': salt,
        'iterations': iterations,
      });
      if (generation != _generation || AppLockState.isLocked) {
        throw StateError('应用已锁定，请重新操作');
      }
      await _saveCredential(
        id,
        jsonEncode({
          'version': 1,
          'mode': 'password',
          'iterations': iterations,
          'salt': base64Encode(salt),
          'hash': base64Encode(hash),
        }),
        WorkspaceUnlockMode.password,
      );
    } finally {
      _busy.remove(id);
    }
  }

  Future<void> _saveCredential(
    String id,
    String value,
    WorkspaceUnlockMode mode,
  ) async {
    final generation = _generation;
    final previous = await _store.read(id);
    if (generation != _generation || AppLockState.isLocked) {
      throw StateError('验证已失效，请重新操作');
    }
    final wasProtected = isProtected(id);
    final wasSystem = _systemProtected.contains(id);
    // Revoke access while the two stores are being updated.
    _protected.add(id);
    lock(id);
    try {
      await _store.write(id, value);
      if (await _store.read(id) != value) {
        throw StateError('验证设置未能写入系统安全存储');
      }
      await persistProtection(id, true);
    } catch (_) {
      // A failed DB/native refresh must not silently change the old password.
      // Restore both stores before publishing the previous policy again.
      try {
        if (previous == null) {
          await _store.delete(id);
        } else {
          await _store.write(id, previous);
        }
        await persistProtection(id, wasProtected);
      } catch (_) {
        // Keep the in-memory gate closed if restoring persistent state fails.
        throw StateError('安全存储暂不可用，工作区保持锁定。请稍后重试。');
      }
      if (!wasProtected) _protected.remove(id);
      if (wasSystem) {
        _systemProtected.add(id);
      } else {
        _systemProtected.remove(id);
      }
      lock(id);
      throw StateError('未能保存验证设置，原设置已恢复。请稍后重试。');
    }
    if (mode == WorkspaceUnlockMode.system) {
      _systemProtected.add(id);
    } else {
      _systemProtected.remove(id);
    }
    lock(id);
  }

  Future<void> removePassword(String id, String oldPassword) async {
    if (!await _verifyCurrent(id, oldPassword)) throw StateError('未通过当前验证');
    final generation = _generation;
    if (!_busy.add(id)) throw StateError('正在处理，请稍后重试');
    try {
      if (generation != _generation || AppLockState.isLocked) {
        throw StateError('应用已锁定，请重新操作');
      }
      try {
        await persistProtection(id, false);
      } catch (_) {
        // persistProtection may have committed its DB flag before a native
        // autofill refresh failed. Restore protection before reporting failure.
        try {
          await persistProtection(id, true);
        } catch (_) {
          lock(id);
          throw StateError('安全存储暂不可用，工作区保持锁定。请稍后重试。');
        }
        lock(id);
        throw StateError('未能关闭验证，原设置已恢复。请稍后重试。');
      }
      _protected.remove(id);
      _systemProtected.remove(id);
      lock(id);
      // The access policy is already disabled. A stale verifier is harmless
      // and will be replaced if the user sets a new password later.
      try {
        await _store.delete(id);
      } catch (_) {}
    } finally {
      _busy.remove(id);
    }
  }

  Future<void> forgetDeletedWorkspace(String id) async {
    if (!canAccess(id)) throw StateError('请先解锁工作区');
    if (isProtected(id)) {
      await persistProtection(id, false);
      try {
        await _store.delete(id);
      } catch (_) {}
    }
    _protected.remove(id);
    _systemProtected.remove(id);
    _failures.remove(id);
    _blockedUntil.remove(id);
    lock(id);
  }

  @override
  void dispose() {
    AppLockState.listenable.removeListener(_onAppLock);
    super.dispose();
  }
}
