import 'package:BPOS/widgets/keys.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a touch outside a text field lets go of it', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var pressed = 0;
    await t.pumpWidget(MaterialApp(
      builder: (_, child) => TapOutsideUnfocus(child: child!),
      home: Scaffold(
        body: KeyScope(
          autofocus: true,
          keys: [Hotkey(const CharacterActivator('/'), () => pressed++)],
          child: const Column(children: [TextField(), SizedBox(height: 200), Text('elsewhere')]),
        ),
      ),
    ));
    await t.tap(find.byType(TextField));
    await t.pump();
    expect(isTyping(), isTrue);

    await t.tap(find.text('elsewhere'));
    await t.pump();
    expect(isTyping(), isFalse);
    await t.sendKeyEvent(LogicalKeyboardKey.slash, character: '/');
    expect(pressed, 1, reason: 'screen shortcuts still work');
    debugDefaultTargetPlatformOverride = null;
  });
}
