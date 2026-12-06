import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loro_crdt/loro_crdt.dart' as loro;
import 'package:tnote/models/document.dart';
import 'package:tnote/services/collaboration_replica.dart';
import 'package:tnote/widgets/note_editor.dart';
import 'package:tnote/services/publish_file.dart';

void main() {
  test('SMBで排他的renameが未対応でも完全な操作を公開し、既存ファイルと権限エラーを保持する', () {
    final dir = Directory.systemTemp.createTempSync('tnote-block-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final packet = File('${dir.path}/packet.part')..writeAsStringSync('sealed');
    final target = File('${dir.path}/${'a' * 64}.op');
    void unsupported(String _, String dest) => throw FileSystemException(
      'rename',
      dest,
      const OSError('renamex_np', 45),
    );
    publishOperationBlock(packet.path, target.path, exclusive: unsupported);
    expect(target.readAsStringSync(), 'sealed');
    packet.writeAsStringSync('keep');
    expect(
      () => publishOperationBlock(
        packet.path,
        target.path,
        exclusive: unsupported,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(target.readAsStringSync(), 'sealed');
    expect(packet.readAsStringSync(), 'keep');
    target.deleteSync();
    expect(
      () => publishOperationBlock(
        packet.path,
        target.path,
        exclusive: (_, dest) {
          throw FileSystemException(
            'denied',
            dest,
            const OSError('renamex_np', 13),
          );
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(target.existsSync(), isFalse);
  });
  testWidgets('3台が順番に受信直後の入力・日本語確定・改行・空段落を表示する', (tester) async {
    final replicas = List.generate(3, (_) => CollaborationReplica());
    final editors = List.generate(3, (_) => GlobalKey<NoteEditorState>());
    final subscriptions = <loro.LoroSubscription>[];
    final packets = <Uint8List>[];
    final tab = NoteTab.create('入力試験');
    final seed = replicas.first.change(
      () => replicas.first.applyText(tab.id, [
        {'insert': '\n'},
      ]),
    );
    for (final replica in replicas.skip(1)) {
      replica.receive(seed);
    }
    addTearDown(() {
      for (final sub in subscriptions) {
        sub.unsubscribe();
      }
      for (final replica in replicas) {
        replica.close();
      }
    });
    for (var i = 0; i < 3; i++) {
      subscriptions.add(
        replicas[i].body(tab.id).subscribe((event) {
          if (event.by != loro.EventTrigger.import) return;
          for (final e in event.events) {
            final diff = e.diff as loro.TextDiff;
            editors[i].currentState!.receiveOperations([
              for (final op in diff.delta) op.toJson(),
            ]);
          }
        }),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          FlutterQuillLocalizations.delegate,
        ],
        home: Scaffold(
          body: Stack(
            children: [
              for (var i = 0; i < 3; i++)
                NoteEditor(
                  key: editors[i],
                  tab: NoteTab.create('入力試験'),
                  fontSize: 18,
                  readOnly: false,
                  onChanged: (_, _) {},
                  onOperation: (ops) {
                    final block = replicas[i].change(
                      () => replicas[i].applyText(tab.id, ops),
                    );
                    packets.add(block);
                    for (var j = 0; j < 3; j++) {
                      if (i != j) replicas[j].receive(block);
                    }
                  },
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final views = tester
        .widgetList<QuillEditor>(find.byType(QuillEditor, skipOffstage: false))
        .toList();
    var expected = '';
    for (var i = 0; i < 3; i++) {
      final controller = views[i].controller;
      void append(String text) {
        final offset = expected.length;
        controller.replaceText(
          offset,
          0,
          text,
          TextSelection.collapsed(offset: offset + text.length),
        );
        expected += text;
      }

      views[i].focusNode.requestFocus();
      await tester.pumpAndSettle();
      for (final text in ['端末${i + 1}ABC', '\n', '二行目', '\n', '\n', '四行目']) {
        if (text == '二行目') {
          final start = expected.length;
          const kana = 'にぎょうめ';
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '$expected$kana\n',
              selection: TextSelection.collapsed(offset: start + kana.length),
              composing: TextRange(start: start, end: start + kana.length),
            ),
          );
          await tester.pump();
          expect(editors[i].currentState!.inputInProgress, isTrue);
          expected += text;
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '$expected\n',
              selection: TextSelection.collapsed(offset: expected.length),
            ),
          );
        } else {
          append(text);
        }
        await tester.pump();
        expect(tester.takeException(), isNull, reason: '送信元 $i、入力 "$text"');
        for (var j = 0; j < 3; j++) {
          expect(replicas[j].body(tab.id).toString(), '$expected\n');
          expect(
            views[j].controller.document.root.toPlainText(),
            '$expected\n',
            reason: '$i → $j の表示',
          );
        }
      }
    }
    expect(packets, isNotEmpty);
    final reopened = CollaborationReplica();
    try {
      reopened.receive(seed);
      for (final packet in packets.reversed) {
        reopened.receive(packet);
        reopened.receive(packet);
      }
      expect(reopened.body(tab.id).toString(), '$expected\n');
    } finally {
      reopened.close();
    }
    // A v1.5.3 peer retained the final newline before inserting another.
    editors.first.currentState!.receiveOperations([
      {'retain': expected.length + 1},
      {'insert': '\n'},
    ]);
    await tester.pump();
    expect(views.first.controller.document.root.toPlainText(), '$expected\n\n');
  });
}
