import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tnote/models/document.dart';
import 'package:tnote/services/document_store.dart';
import 'package:tnote/services/automatic_collaboration.dart';
import 'package:tnote/services/collaboration_session.dart';

void main() {
  test('シミュレーター専用の共同編集データ', () async {
    final id = Platform.environment['TNOTE_TEST_SIMULATOR'] ?? '';
    if (!RegExp(r'^[A-F0-9-]{36}$').hasMatch(id)) fail('専用のシミュレーターを指定してください');
    final list = await Process.run('xcrun', [
      'simctl',
      'list',
      'devices',
      '-j',
    ]);
    final devices = (jsonDecode(list.stdout)['devices'] as Map).values.expand(
      (v) => v as List,
    );
    final device = devices.singleWhere((d) => d['udid'] == id);
    expect(device['state'], 'Booted');
    expect(device['name'], startsWith('TNote-verify-'));
    final result = await Process.run('xcrun', [
      'simctl',
      'get_app_container',
      id,
      'com.tnote.app',
      'group.com.tnote.app.drive',
    ]);
    expect(result.exitCode, 0);
    final group = (result.stdout as String).trim();
    expect(
      group,
      contains('/CoreSimulator/Devices/$id/data/Containers/Shared/AppGroup/'),
    );
    final support = Directory('build/ios-fixture/$id');
    final mode = Platform.environment['TNOTE_FIXTURE'] ?? 'seed';
    expect(mode, isIn(['seed', 'edit', 'check']));
    final folder = Directory('$group/NoteRooms/${'d' * 64}');
    final file = File('${folder.path}/共同編集 テスト.tnote');
    final second = mode != "seed";
    expect(await folder.exists(), second);
    if (!second) {
      await folder.create(recursive: true);
      final doc = NoteDocument.create(1)..customName = '日本語のメモ';
      doc.activeTab.delta = [
        {'insert': '一行目\n\n三行目\n'},
      ];
      doc.activeTab.text = '一行目\n\n三行目\n';
      await DocumentStore().save(doc, file.path, create: true);
    }
    final room = await AutomaticCollaboration.prepare(
      source: file,
      support: support,
    );
    if (!second) {
      await File('${folder.path}/document.json').writeAsString(
        jsonEncode({
          'room': room.room,
          'name': '共同編集 テスト.tnote',
          'scope': '${'a' * 32}.${'b' * 32}',
        }),
      );
    } else {
      final s = await CollaborationSession.open(
        support: room.cacheIn(Directory('${support.path}/collaboration-v1')),
        exchange: folder,
        code: room.key,
      );
      await s.sync();
      final id = s.replica.workspace().documents.first.activeTabId;
      if (mode == 'check') {
        final body = s.replica.body(id).toString().toLowerCase();
        expect(body, contains('別端末の編集'));
        expect(body, contains('三行目'));
        expect(body, contains('qw\n\nv'));
        expect(body, isNot(contains('qwp')));
        expect(jsonEncode(s.replica.content(id)), contains('bold'));
      } else {
        expect(s.replica.body(id).toString(), isNot(contains('別端末の編集')));
        s.edit(
          (r) => r.applyText(id, [
            {
              'insert': '別端末の編集\n',
              'attributes': {'bold': true},
            },
          ]),
        );
        await s.sync();
      }
      await s.shutdown();
    }
  });
}
