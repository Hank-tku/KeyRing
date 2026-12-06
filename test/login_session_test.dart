import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/screens/lock_screen.dart';
import 'package:key_ring/screens/passcode_screen.dart';

void main() {
  const channel = MethodChannel('plugins.flutter.io/local_auth');

  for (final hasBiometrics in [true, false]) {
    testWidgets(
      'opening KeyRing starts the default auth (biometrics: $hasBiometrics)',
      (tester) async {
        final authentication = Completer<bool>();
        final requests = <bool>[];
        int unlocks = 0;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getAvailableBiometrics') {
            return hasBiometrics ? ['fingerprint'] : <String>[];
          }
          if (call.method == 'authenticate') {
            requests.add((call.arguments as Map)['biometricOnly'] as bool);
            return authentication.future;
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          MaterialApp(home: LoginScreen(onUnlocked: () => unlocks++)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(requests, [hasBiometrics]);
        expect(unlocks, 0);

        authentication.complete(true);
        await tester.pumpAndSettle();
        expect(unlocks, 1);
        expect(requests, [hasBiometrics]);
      },
    );
  }

  testWidgets('after locking, Enter activates the focused default button', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    int requests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getAvailableBiometrics') return ['fingerprint'];
      if (call.method == 'authenticate') {
        requests++;
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          autoAuthenticate: false,
          unlockRequest: 1,
          onUnlocked: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(requests, 1);

    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          autoAuthenticate: false,
          unlockRequest: 2,
          onUnlocked: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, 2);
  });

  for (final fingerprint in [true, false]) {
    testWidgets(
      '${fingerprint ? 'fingerprint' : 'device password'} repeated clicks request one OS authentication',
      (tester) async {
        final authentication = Completer<bool>();
        int requests = 0;
        int unlocks = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            switch (call.method) {
              case 'getAvailableBiometrics':
                return ['fingerprint'];
              case 'authenticate':
                requests++;
                return authentication.future;
              default:
                return true;
            }
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: LoginScreen(
              autoAuthenticate: false,
              onUnlocked: () => unlocks++,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final callback = fingerprint
            ? tester
                  .widget<FilledButton>(
                    find.widgetWithText(FilledButton, '指纹解锁'),
                  )
                  .onPressed!
            : tester
                  .widget<OutlinedButton>(
                    find.widgetWithText(OutlinedButton, '密码解锁'),
                  )
                  .onPressed!;
        callback();
        callback();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(requests, 1);
        expect(unlocks, 0);
        if (!fingerprint) expect(find.byType(PasscodeScreen), findsOneWidget);
        authentication.complete(true);
        await tester.pumpAndSettle();
        expect(unlocks, 1);
        expect(requests, 1);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
