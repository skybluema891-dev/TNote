import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tnote/models/document.dart';
import 'package:tnote/services/automatic_collaboration.dart';
import 'package:tnote/services/collaboration_session.dart';
import 'package:tnote/services/document_store.dart';
import 'package:tnote/services/drive_document.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('期限の10分前に再接続を案内し、拒否と通信断を区別', () {
    final now = DateTime.utc(2027, 1, 2);
    final expiry = now.add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    expect(DriveSync.renewalDue(expiry + 1, now), isFalse);
    expect(DriveSync.renewalDue(expiry, now), isTrue);
    expect(
      DriveSync.renewalDue(expiry, now.add(const Duration(hours: 1))),
      isTrue,
    );
    expect(DriveSync.stopForExpiry(expiry, now), isFalse);
    final boundary = now.add(const Duration(minutes: 9, seconds: 57));
    expect(DriveSync.stopForExpiry(expiry + 1, boundary), isFalse);
    expect(DriveSync.stopForExpiry(expiry, boundary), isTrue);
    expect(DriveSync.stopForExpiry(expiry, now.add(const Duration(hours: 1))), isTrue);
    expect(DriveSync.failureMessage('renew'), contains('期限'));
    expect(DriveSync.failureMessage('denied'), contains('登録'));
    expect(DriveSync.failureMessage('offline'), contains('自動再試行'));
  });

  test('引き渡しに必要な操作の欠落・重複・不正な名前を拒否', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final id = 'a' * 64, room = 'b' * 64, name = '${'c' * 64}.op';
    final dir = Directory(p.join(root.path, id));
    final blocks = await Directory(p.join(dir.path, 'TNote-$room'))
        .create(recursive: true);
    final file = await File(p.join(dir.path, 'メモ 1.tnote')).create();
    await AutomaticCollaboration.association(file).writeAsString(
      jsonEncode({'format': 'TNote automatic collaboration v2', 'room': room}),
    );
    Future<DriveDocument> resolve(List<String> names) async {
      await File(p.join(dir.path, 'document.json')).writeAsString(
        jsonEncode({
          'scope': '${'d' * 32}.${'e' * 32}',
          'name': p.basename(file.path),
          'room': room,
          'operations': names,
          'timing': {'tap': 1000, 'name': 'private', 'open': 2, 'scoped': 1, 'pairMs': 25, 'parallelLinkMs': 10},
        }),
      );
      return DriveDocument.resolve(DriveDocument.prefix + id, root: root);
    }

    await expectLater(resolve([name]), throwsFormatException);
    await File(p.join(blocks.path, name)).create();
    await expectLater(resolve([name, name]), throwsFormatException);
    await expectLater(resolve(['../$name']), throwsFormatException);
    final doc = await resolve([name]);
    expect(doc.operations, {name});
    await doc.recordOpen(root, 1250, 1333);
    await doc.recordOpen(root, 1800, 1888);
    final records = jsonDecode(
      await File(p.join(root.path, 'drive-open.json')).readAsString(),
    ) as List;
    expect(records.single, {
      'tap': 1000,
      'open': 2,
      'scoped': 1,
      'pairMs': 25,
      'parallelLinkMs': 10,
      'received': 1250,
      'ready': 1333,
      'totalMs': 333,
    });
  });

  test('引き渡しURLから任意のパスを開かない', () async {
    for (final url in [
      'tnote://drive/../bad',
      'tnote://drive/file',
      'file:///Users/example',
    ]) {
      await expectLater(
        DriveDocument.resolve(url, root: Directory.systemTemp),
        throwsFormatException,
      );
    }
  });

  test('6個の独立した端末・同時編集・切断中の再起動・応答消失後の再送', () async {
    final root = await Directory.systemTemp.createTemp('drive-six-');
    final seed = File(p.join(root.path, '日本語 空白.tnote'));
    final doc = NoteDocument.create(1);
    await DocumentStore().save(doc, seed.path, create: true);
    final initial = await AutomaticCollaboration.prepare(
      source: seed,
      support: Directory(p.join(root.path, 'one')),
    );
    final blocks = <String, List<int>>{};
    var disconnect = true, lostReply = true, editBeforeAck = false;
    final port = Platform.environment['TNOTE_LOOPBACK_PORT'];
    var scope = '${'a' * 32}.${'b' * 32}';
    Future<Map<String, dynamic>> Function(Map<String, Object>)? remote;
    if (port != null) {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        int.parse(port),
      );
      final lines = StreamIterator(
        socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      var tail = Future.value();
      remote = (input) {
        final result = tail.then((_) async {
          socket.writeln(
            jsonEncode({
              ...input,
              'token': Platform.environment['TNOTE_LOOPBACK'],
            }),
          );
          if (!await lines.moveNext().timeout(const Duration(seconds: 10))) {
            throw StateError('Host stopped');
          }
          return jsonDecode(lines.current) as Map<String, dynamic>;
        });
        tail = result.then<void>((_) {}, onError: (Object _) {});
        return result;
      };
      addTearDown(() async {
        await socket.close();
        await lines.cancel();
        socket.destroy();
      });
      scope =
          (await remote({
                'doc': base64Encode(await seed.readAsBytes()),
                'sidecar': base64Encode(
                  await AutomaticCollaboration.association(seed).readAsBytes(),
                ),
              }))['scope']
              as String;
    }
    final sessions = <int, CollaborationSession>{};
    final links = <int, DriveSync>{};
    addTearDown(() async {
      for (final v in sessions.values) {
        await v.shutdown();
      }
      await root.delete(recursive: true);
    });
    Future<void> open(int i) async {
      final support = Directory(p.join(root.path, 'support-$i'));
      final id = sha256.convert([i]).toString();
      final dir = Directory(p.join(root.path, id));
      if (!await dir.exists()) {
        await dir.create();
        final name = p.basename(seed.path);
        final dest = await seed.copy(p.join(dir.path, name));
        await AutomaticCollaboration.association(seed)
            .copy(AutomaticCollaboration.association(dest).path);
        await File(p.join(dir.path, 'document.json')).writeAsString(
          jsonEncode({'name': name, 'scope': scope, 'room': initial.room}),
        );
        final room = 'TNote-${initial.room}';
        final folder = await Directory(p.join(dir.path, room)).create();
        await for (final f in Directory(p.join(root.path, room)).list()) {
          if (f is File && f.path.endsWith('.op')) {
            await f.copy(p.join(folder.path, p.basename(f.path)));
            blocks[p.basename(f.path)] = await f.readAsBytes();
          }
        }
      }
      final drive = await DriveDocument.resolve(
        DriveDocument.prefix + id,
        root: root,
      );
      final room = await AutomaticCollaboration.prepare(
        source: drive.source,
        support: support,
        stableScope: id,
      );
      final session = await CollaborationSession.open(
        support: room.cacheIn(
          Directory(p.join(support.path, 'collaboration-v1')),
        ),
        exchange: dir,
        code: room.key,
      );
      sessions[i] = session;
      await session.sync();
      drive.checkApplied(session);
      expect(session.replica.titles.isEmpty, isFalse);
      links[i] = DriveSync(
        session,
        drive,
        transport: (data) async {
          if (i == 5 && disconnect) throw const SocketException('offline');
          expect(data['room'], initial.room);
          expect(data['scope'], scope);
          final response = await remote?.call({'client': i, 'body': data});
          if (response != null && data['action'] != 'write') return response;
          if (data['action'] == 'list') {
            final cursor = data['cursor'] as int;
            return {
              'blocks': [
                for (final block in blocks.entries.skip(cursor))
                  {
                    'name': block.key,
                    'id': block.key,
                    'size': block.value.length,
                    'hash': sha256.convert(block.value).toString(),
                  },
              ],
              'cursor': blocks.length,
              'more': false,
            };
          }
          final name = data['name'] as String;
          if (data['action'] == 'read') {
            return {'data': base64Encode(blocks[name]!)};
          }
          expect(data['action'], 'write');
          final bytes = base64Decode(data['data'] as String);
          expect(sha256.convert(bytes).toString(), data['hash']);
          blocks.putIfAbsent(name, () => bytes);
          if (i == 1 && lostReply) {
            lostReply = false;
            throw const SocketException('lost ack');
          }
          if (editBeforeAck && i == 3) {
            editBeforeAck = false;
            sessions[3]!.edit(
              (r) => r.applyText(doc.activeTabId, [
                {'insert': '送信中の入力'},
              ]),
            );
          }
          return response ?? {'stored': true};
        },
      );
    }

    for (var i = 0; i < 6; i++) {
      await open(i);
    }
    final paused = links[5]!;
    sessions[5]!.paused = true;
    paused.pauseChanged();
    expect(paused.canSwitchDocument, isFalse);
    paused.markPending();
    await paused.exchange();
    expect(paused.status.value, contains('一時停止中'));
    sessions[5]!.paused = false;
    paused.pauseChanged();
    expect(paused.status.value, contains('同期待ち'));
    final tab = doc.activeTabId;
    final timer = Stopwatch()..start();
    for (var i = 0; i < 6; i++) {
      sessions[i]!.edit((r) {
        r.applyText(tab, [
          {
            'insert': '端末$i\n\n',
            'attributes': {'bold': true},
          },
        ]);
        if (i == 1) r.meta(doc.id)['name'] = '日本語タイトル';
        if (i == 2) r.meta(tab)['name'] = '変更したタブ';
      });
    }
    await expectLater(links[5]!.exchange(), throwsA(isA<SocketException>()));
    expect(links[5]!.canSwitchDocument, isFalse);
    await sessions[5]!.shutdown();
    await open(5);
    expect(sessions[5]!.replica.body(tab).toString(), contains('端末5'));
    await expectLater(links[1]!.exchange(), throwsA(isA<SocketException>()));
    disconnect = false;
    for (var round = 0; round < 3; round++) {
      await Future.wait(links.values.map((e) => e.exchange()));
    }
    final first = sessions[0]!.replica;
    for (final s in sessions.values) {
      final body = s.replica.body(tab).toString();
      for (var i = 0; i < 6; i++) {
        expect('端末$i\n\n'.allMatches(body).length, 1);
      }
      expect(s.replica.content(tab), first.content(tab));
      expect(s.replica.meta(doc.id)['name'], '日本語タイトル');
      expect(s.replica.meta(tab)['name'], '変更したタブ');
    }
    expect(jsonEncode(first.content(tab)), contains('bold'));
    if (remote != null) {
      // ignore: avoid_print
      print(
        'TLS integration: 6 replicas including outage and restart converged within ${timer.elapsedMilliseconds} ms (three explicit rounds)',
      );
    }
    sessions[3]!.edit(
      (r) => r.applyText(tab, [
        {'delete': 1},
      ]),
    );
    editBeforeAck = true;
    await links[3]!.exchange();
    expect(links[3]!.status.value, contains('同期待ち'));
    expect(links[3]!.canSwitchDocument, isFalse);
    await links[3]!.exchange();
    expect(links[3]!.canSwitchDocument, isTrue);
    expect(links[3]!.status.value, contains('同期済み'));
    await Future.wait(links.values.map((e) => e.exchange()));
    for (final s in sessions.values) {
      expect(s.replica.content(tab), first.content(tab));
      expect(s.replica.body(tab).toString(), contains('送信中の入力'));
    }
    if (remote != null) {
      // No calls to exchange or sync during these samples.
      for (final link in links.values) {
        link.start();
      }
      try {
        final samples = <int>[];
        for (var i = 0; i < 6; i++) {
          final marker = '自動反映$i';
          timer.reset();
          sessions[i]!.edit(
            (r) => r.applyText(tab, [
              {'insert': marker},
            ]),
          );
          while (!sessions.values.every(
            (s) => s.replica.body(tab).toString().contains(marker),
          )) {
            if (timer.elapsed.inSeconds >= 8) {
              fail('Automatic transfer timed out');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          samples.add(timer.elapsedMilliseconds);
        }
        // ignore: avoid_print
        print(
          'Automatic transfer to all replicas, milliseconds by writer = $samples',
        );
        expect(samples.every((ms) => ms <= 2000), isTrue);
      } finally {
        for (final link in links.values) {
          link.dispose();
        }
      }
    }
  });
}
