import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tnote/models/document.dart';
import 'package:tnote/widgets/note_editor.dart';

void main() {
  testWidgets('Windowsで逆向き選択をコピーし文末へ一度だけ貼り付ける', (tester) async {
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final operations = <List<dynamic>>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          FlutterQuillLocalizations.delegate,
        ],
        home: Scaffold(
          body: NoteEditor(
            tab: NoteTab.create('試験'),
            desktop: true,
            fontSize: 18,
            readOnly: false,
            onChanged: (_, _) {},
            onOperation: operations.add,
          ),
        ),
      ),
    );
    final editor = tester.widget<QuillEditor>(find.byType(QuillEditor));
    editor.focusNode.requestFocus();
    await tester.pumpAndSettle();
    const body = '先頭\n\n\n日本語';
    editor.controller.replaceText(
      0,
      0,
      body,
      TextSelection.collapsed(offset: body.length),
    );
    await tester.pumpAndSettle();
    Future<void> chord(
      LogicalKeyboardKey modifier,
      LogicalKeyboardKey key,
    ) async {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
    }

    await chord(LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.home);
    expect(
      editor.controller.selection.textInside(
        editor.controller.document.toPlainText(),
      ),
      '日本語',
    );
    await chord(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyC);
    expect(clipboard, '日本語');
    await chord(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.end);
    expect(editor.controller.selection.isCollapsed, isTrue);
    operations.clear();
    await chord(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyV);
    expect(editor.controller.document.toPlainText(), '${body}日本語\n');
    expect(operations, hasLength(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(editor.controller.document.toPlainText(), '${body}日本\n');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
