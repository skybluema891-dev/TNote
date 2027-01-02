import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tnote/models/document.dart';
import 'package:tnote/services/document_store.dart';
import 'package:tnote/services/drive_document.dart';
import 'package:tnote/services/drive_share.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('端末だけでv2を準備し再送しても同じSQLite・履歴を使う', () async {
    final root = await Directory.systemTemp.createTemp('drive-share-');
    addTearDown(() => root.delete(recursive: true));
    final docs = [NoteDocument.create(1), NoteDocument.create(2)];
    docs.first.tabs.add(NoteTab.create('二 番'));
    docs.first.tabs.last
      ..text = '日本語\n\n空行'
      ..delta = [
        {'insert': '日本語\n\n空行\n'},
      ];
    Future<String> stage() => DriveShare.stage(
      documents: docs,
      active: docs.last.id,
      name: '日本語 空白',
      support: Directory(p.join(root.path, 'support')),
      root: root,
    );
    final id = await stage();
    final folder = p.join(root.path, 'New', id);
    final file = File(p.join(folder, '日本語 空白.tnote'));
    final info = jsonDecode(
      await File(p.join(folder, 'ready.json')).readAsString(),
    );
    final sidecar = jsonDecode(
      await File('${file.path}.collaboration.json').readAsString(),
    );
    final store = DocumentStore();
    expect(sidecar['source_sha256'], await store.currentFingerprint(file.path));
    expect(sidecar['room'], info['room']);
    final room = Directory(p.join(folder, 'TNote-${info['room']}'));
    final ops = room
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.op'))
        .toList();
    expect(ops, isNotEmpty);
    expect(await stage(), id);
    expect(await store.currentFingerprint(file.path), sidecar['source_sha256']);
    final data = await store.openWorkspace(file.path);
    expect(data.documents.first.tabs.last.text, '日本語\n\n空行');
    expect(data.activeDocumentId, docs.last.id);
    expect(data.documents.first.id, docs.first.id);
    docs.first.tabs.last.name = '変更後';
    expect(await stage(), isNot(id));
  });
  test('WindowsとiOSで不正なファイル名を拒否', () {
    for (final name in [
      '../a',
      '/tmp/a',
      'CON',
      'a:b',
      'NUL.tnote',
      'a\\b',
      '  ',
    ]) {
      expect(() => DriveShare.filename(name), throwsFormatException);
    }
  });
  test('期限・拒否・未接続と計測できた転送量を区別', () {
    expect(
      [
        'offline',
        'denied',
        'unregistered',
        'renew',
      ].map(DriveSync.failureMessage).toSet(),
      hasLength(4),
    );
    expect(DriveSync.progress('送信', 0, 10, 0), isNot(contains('秒')));
    expect(
      DriveSync.progress('送信', 5, 10, 1000),
      contains('50% ・ 5 / 10 B ・ 5 B/s ・ 残り約1秒'),
    );
  });
}
