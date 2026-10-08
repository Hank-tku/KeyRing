import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_ring/screens/lock_screen.dart';
import 'package:key_ring/screens/passcode_screen.dart';

void main() {
  for (final fingerprint in [true, false]) {
    testWidgets(
      '${fingerprint ? 'fingerprint' : 'device password'} repeated clicks request one OS authentication',
      (tester) async {
        const channel = MethodChannel('plugins.flutter.io/local_auth');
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
