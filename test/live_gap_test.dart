import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tnote/models/document.dart';
import 'package:tnote/services/collaboration_session.dart';
import 'package:tnote/services/document_store.dart';

void main() {
  test('live inputs on a re-imported room repair missing ancestors once, without resetting anyone', () async {
    final temp = await Directory.systemTemp.createTemp('live-gap-');
    addTearDown(() => temp.delete(recursive: true));
    final share = await Directory(p.join(temp.path, 'share')).create();
    final key = CollaborationSession.newKey();
    Future<CollaborationSession> open(String id) => CollaborationSession.open(
      support: Directory(p.join(temp.path, id)),
      exchange: share,
      code: key,
    );
    var a = await open('a');
    final b = await open('b');
    addTearDown(() async {
      await a.shutdown();
      await b.shutdown();
    });
    final doc = NoteDocument.create(1);
    final tab = doc.activeTab.id;
    await a.createExchange();
    a.edit(
      (r) =>
          r.seed(StoredWorkspace(documents: [doc], activeDocumentId: doc.id)),
    );
    await a.sync();
    await b.sync();
    List<File> blocks() => a.directory
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.op'))
        .toList();
    final first = blocks().single;
    void type(CollaborationSession s, String text) => s.edit(
      (r) => r.applyText(tab, [
        {'insert': text},
      ]),
    );
    type(a, '先行');
    await a.sync();
    // Retain the source and initial operation only, just as after a partial
    // folder import. The sender's durable journal still has the prior delta.
    final old = blocks().singleWhere((f) => f.path != first.path);
    await old.rename(p.join(temp.path, 'archived.op'));
    await a.shutdown();
    a = await open('a');
    a.repairOnWrite = true;
    b.repairOnWrite = true;
    await a.sync();
    expect(blocks(), hasLength(1));
    type(a, '123');
    await a.sync();
    await b.sync();
    expect(b.replica.content(tab), a.replica.content(tab));
    expect(await old.exists(), isFalse);
    final count = blocks().length;
    await a.sync();
    await b.sync();
    expect(blocks().length, count);
    type(b, '受信後\n\n追記');
    await b.sync();
    await a.sync();
    expect(b.replica.content(tab), a.replica.content(tab));
    expect(blocks().length, count + 1);
    expect(await first.exists(), isTrue);
    a.start();
    b.start();
    final receive = Completer<void>();
    b.onReceive = () {
      if (!receive.isCompleted) receive.complete();
    };
    type(a, '次の入力');
    await receive.future.timeout(const Duration(seconds: 2));
    expect(b.replica.content(tab), a.replica.content(tab));
  });
}
