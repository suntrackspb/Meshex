import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshex/ui/android_input_focus.dart';

void main() {
  testWidgets(
    'сворачивание сохраняет текст и снимает фокус только на Android',
    (tester) async {
      final focus = AndroidInputFocus();
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TextField(focusNode: focus)),
        ),
      );
      final field = find.byType(TextField);
      await tester.enterText(field, 'черновик');
      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      lifecycle(AppLifecycleState.inactive);
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.paused);
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      expect(focus.hasFocus, defaultTargetPlatform != TargetPlatform.android);
      expect(find.text('черновик'), findsOneWidget);
      await tester.tap(field);
      await tester.pump();
      expect(focus.hasFocus, isTrue);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
