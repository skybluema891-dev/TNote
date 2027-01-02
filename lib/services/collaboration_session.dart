import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'collaboration_replica.dart';
import 'document_store.dart';
import 'publish_file.dart';

/// Immutable, authenticated update blocks are exchanged through a private
/// shared directory. SQLite is local to one installation, never on the share.
class CollaborationSession {
  CollaborationSession._(this.directory, this.room, this._key, this._db);
  final Directory directory;
  final String room;
  final SecretKey _key;
  final Database _db;
  final replica = CollaborationReplica();
  final _cipher = AesGcm.with256bits();
  static final _name = RegExp(r'^[0-9a-f]{64}\.op$');
  final _known = <String>{};
  final _pendingNotice = <String>{};
  static const _noticeLimit = 96;
  File get _notice => File(p.join(directory.path, 'recent-v1.idx'));
  Timer? _timer;
  Timer? _hint;
  StreamSubscription<FileSystemEvent>? _watch;
  bool _again = false;

  void _requestSoon() {
    if (_closed || paused || _timer == null) return;
    _hint ??= Timer(const Duration(milliseconds: 22), () {
      _hint = null;
      if (_closed || paused) return;
      if (_sync != null) {
        _again = true;
      } else {
        unawaited(sync());
      }
    });
  }

  void _watchExchange() {
    // A hint only. Unsupported paths, unavailable shares and missed events
    // all continue to use the periodic reconciliation below.
    if (_watch != null || _closed || _timer == null) return;
    try {
      _watch = directory.watch().listen(
        (event) {
          final target = event is FileSystemMoveEvent
              ? event.destination
              : null;
          if (event.path.endsWith('.op') ||
              (target?.endsWith('.op') ?? false)) {
            _requestSoon();
          }
        },
        onError: (Object _) {},
        onDone: () {
          _watch = null;
        },
      );
    } on FileSystemException {
      // The periodic read reports actual access errors.
    } on UnsupportedError {
      // Watching is optional.
    }
  }

  Future<void>? _sync;
  bool _closed = false;
  bool Function()? deferReceive;
  void Function()? onReceive;
  void Function()? onStatus;
  String status = '端末内に保存済み・同期待ち';
  bool localFailure = false;
  Uint8List? _unsaved;
  int _localRevision = 0;
  int get localRevision => _localRevision;
  bool get publicationPending =>
      _closed || localFailure || _unsaved != null ||
      _db.select('SELECT 1 FROM blocks WHERE published=0 LIMIT 1').isNotEmpty;
  bool exchangeVerified = false;
  bool appliedBlock(String name) =>
      _name.hasMatch(name) && _known.contains(name.substring(0, 64));
  bool paused = false;

  static Future<void> _publish(String staged, String finalPath) =>
      Isolate.run(() => publishOperationBlock(staged, finalPath));

  static String newKey() {
    final rng = Random.secure();
    return base64UrlEncode(List.generate(32, (_) => rng.nextInt(256)));
  }

  static String roomId(List<int> raw) => hashes.sha256.convert([
    ...utf8.encode('TNote room 1'),
    ...raw,
  ]).toString();

  static Future<CollaborationSession> open({
    required Directory support,
    required Directory exchange,
    required String code,
  }) async {
    Uint8List raw;
    try {
      raw = base64Url.decode(code.trim());
    } catch (_) {
      throw const FormatException('参加キーが正しくありません。');
    }
    if (raw.length != 32) throw const FormatException('参加キーが正しくありません。');
    final room = roomId(raw);
    await support.create(recursive: true);
    final db = openNoteDatabase(
      p.join(support.path, '$room.sqlite'),
      OpenMode.readWriteCreate,
    );
    final session = CollaborationSession._(
      Directory(windowsLongPath(p.join(exchange.path, 'TNote-$room'))),
      room,
      SecretKey(raw),
      db,
    );
    try {
      db.execute('PRAGMA busy_timeout=3000');
      db.execute('PRAGMA synchronous=FULL');
      db.execute(
        'CREATE TABLE IF NOT EXISTS blocks (id TEXT PRIMARY KEY, data BLOB NOT NULL, published INTEGER NOT NULL)',
      );
      db.execute(
        'CREATE TABLE IF NOT EXISTS history (seq INTEGER PRIMARY KEY, at INTEGER NOT NULL)',
      );
      db.execute(
        "CREATE TRIGGER IF NOT EXISTS remember_block AFTER INSERT ON blocks BEGIN INSERT INTO history VALUES (NEW.rowid,unixepoch()); END",
      );
      for (final row in db.select(
        'SELECT id,data FROM blocks ORDER BY rowid',
      )) {
        session.replica.receive(row['data'] as Uint8List);
        session._known.add(row['id'] as String);
      }
      return session;
    } catch (_) {
      session.replica.close();
      db.close();
      rethrow;
    }
  }

  void edit(void Function(CollaborationReplica replica) edit) {
    if (localFailure) throw StateError(status);
    final delta = replica.change(() => edit(replica));
    _unsaved = delta;
    _persistPending();
  }

  /// The same SQLite original can be opened on two disconnected mirrors.
  /// Generate only its immutable initial operations with the reserved peer.
  /// Subsequent changes always use the live replica's independent peer.
  void seedAutomatic(StoredWorkspace workspace, String name) {
    if (replica.titles.isNotEmpty) return;
    final seed = CollaborationReplica();
    try {
      seed.document.peerId = CollaborationReplica.genesisPeer;
      seed.document.setRecordTimestamp(false);
      seed.seed(workspace, canonicalText: true);
      seed.document.getMap('workspace')['name'] = name;
      seed.document.commit(timestamp: 0);
      final packet = seed.document.exportUpdates();
      replica.receive(packet);
      _unsaved = packet;
      if (!_persistPending()) throw StateError(status);
    } finally {
      seed.close();
    }
  }

  bool _persistPending() {
    final delta = _unsaved;
    if (delta == null) return true;
    final id = hashes.sha256.convert(delta).toString();
    try {
      _db.execute('INSERT OR IGNORE INTO blocks VALUES (?,?,0)', [id, delta]);
      _known.add(id);
      _localRevision++;
      _unsaved = null;
      localFailure = false;
    } catch (_) {
      localFailure = true;
      _setStatus('端末内に保存できません。画面を開いたまま空き容量を確認してください。');
      return false;
    }
    _requestSoon();
    _setStatus(paused ? '通信を一時停止中・端末内に保存済み' : '端末内に保存済み・同期待ち');
    return true;
  }

  Future<void> createExchange() async {
    // Creating a new room requires an online, user-selected parent.
    if (!await directory.parent.exists()) {
      throw const FileSystemException('共有先に接続できません。');
    }
    await directory.create();
  }

  void start() {
    _timer ??= Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => unawaited(sync()),
    );
    _watchExchange();
    unawaited(sync());
  }

  void _setStatus(String value) {
    if (!_closed && status != value) {
      status = value;
      onStatus?.call();
    }
  }

  Future<void> sync() {
    if (_closed || paused || !_persistPending()) return Future.value();
    return _sync ??= _exchange().whenComplete(() {
      _sync = null;
      if (_again) {
        _again = false;
        _requestSoon();
      }
    });
  }

  // A scoped, automatic room can be re-imported with a subset of the
  // operations from its previous incarnation. A durable published bit alone
  // does not mean a new peer has the causal parents of our next keystroke.
  // Never fill a removed/empty room or send cached history just by opening it.
  bool repairOnWrite = false;
  Set<String>? _lastMissing;
  Future<void> _repairCausalGap(Set<String> visible, List<int> aad) async {
    if (!repairOnWrite || visible.isEmpty || _closed || paused) return;
    final missing = _known.difference(visible);
    if (missing.isEmpty) {
      _lastMissing = null;
      return;
    }
    final rows = _db.select('SELECT id,published FROM blocks ORDER BY rowid');
    final publishedGap = <String>{
      for (final row in rows)
        if (row['published'] == 1 && missing.contains(row['id']))
          row['id'] as String,
    };
    if (publishedGap.isEmpty) {
      _lastMissing = null;
      return;
    }
    if (_lastMissing?.length == publishedGap.length &&
        _lastMissing!.containsAll(publishedGap)) {
      return;
    }
    // Require an authenticated common block in this exact, existing room.
    // A stale listing, a new export or an unrelated directory is not enough.
    final common = visible.where(_known.contains);
    if (common.isEmpty) return;
    final id = common.first;
    final file = File(p.join(directory.path, '$id.op'));
    if (!await _regularFile(file) ||
        await _verified(file, id, aad) == null ||
        _closed ||
        paused) {
      return;
    }
    final shared = CollaborationReplica();
    try {
      for (final row in _db.select(
        'SELECT id,data FROM blocks ORDER BY rowid',
      )) {
        if (visible.contains(row['id'])) {
          shared.receive(row['data'] as Uint8List);
        }
      }
      final from = shared.document.oplogVersion;
      if (!from.includes(replica.document.oplogVersion)) {
        // Export operations, not the SQLite snapshot or the editor's text.
        // Keep every previous packet, including offline work, intact. A single
        // content-addressed supplement can unblock already received deltas.
        final bytes = replica.document.exportUpdates(from: from);
        if (bytes.length > 128 * 1024 * 1024 - 28) {
          throw const FormatException('共同編集の不足分を一度に送信できません。');
        }
        final key = hashes.sha256.convert(bytes).toString();
        _db.execute('INSERT OR IGNORE INTO blocks VALUES (?,?,0)', [
          key,
          bytes,
        ]);
        _known.add(key);
      }
      _lastMissing = publishedGap;
    } finally {
      shared.close();
    }
  }

  Future<void> _exchange() async {
    exchangeVerified = false;
    try {
      if (!await directory.exists()) {
        throw const FileSystemException('共有フォルダーが見つかりません');
      }
      final files = <File>[];
      await for (final entry in directory.list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (!_name.hasMatch(name)) continue;
        if (entry is File) {
          files.add(entry);
        } else if (entry is Link && Platform.isWindows) {
          if (_known.contains(name.substring(0, 64))) continue;
          final file = File(entry.path);
          if (await _regularFile(file)) files.add(file);
        }
      }
      final visible = {
        for (final f in files) p.basenameWithoutExtension(f.path),
      };
      // SMB clients may reuse a directory listing for 30 seconds. A direct
      // lookup of a published block by name sees the change immediately.
      for (final id in await _readNotice()) {
        if (_known.contains(id) || visible.contains(id)) continue;
        final file = File(p.join(directory.path, '$id.op'));
        if (await _regularFile(file)) {
          files.add(file);
          visible.add(id);
        }
      }
      final aad = utf8.encode('TNote/1/$room');
      // Reconcile rows written by another window on the same installation.
      bool changed = false;
      if (deferReceive?.call() != true) {
        for (final row in _db.select(
          'SELECT rowid,id FROM blocks WHERE rowid > ? ORDER BY rowid',
          [_seenRow],
        )) {
          final id = row['id'] as String;
          if (!_known.contains(id)) {
            if (deferReceive?.call() == true) break;
            replica.receive(
              _db.select('SELECT data FROM blocks WHERE id=?', [
                    id,
                  ]).single['data']
                  as Uint8List,
            );
            _known.add(id);
            changed = true;
          }
          _seenRow = row['rowid'] as int;
        }
        if (changed) onReceive?.call();
      }
      var damaged = false;
      for (final f in files) {
        final id = p.basenameWithoutExtension(f.path);
        if (_known.contains(id) || deferReceive?.call() == true) continue;
        final plain = await _verified(f, id, aad);
        if (plain == null) {
          damaged = true;
          continue;
        }
        if (_closed || paused || deferReceive?.call() == true) break;
        replica.receive(plain);
        _db.execute('INSERT OR IGNORE INTO blocks VALUES (?,?,1)', [id, plain]);
        _known.add(id);
        onReceive?.call();
      }
      if (!damaged &&
          repairOnWrite &&
          _db
              .select('SELECT 1 FROM blocks WHERE published=0 LIMIT 1')
              .isNotEmpty) {
        await _repairCausalGap(visible, aad);
      }
      for (final row in _db.select(
        'SELECT id,data FROM blocks WHERE published=0',
      )) {
        final id = row['id'] as String;
        if (_closed || paused) return;
        if (!visible.contains(id)) {
          _setStatus('同期中・端末内に保存済み');
          final box = await _cipher.encrypt(
            row['data'] as Uint8List,
            secretKey: _key,
            aad: aad,
          );
          final file = File(p.join(directory.path, '$id.op'));
          final part = File('${file.path}.${replica.document.peerId}.part');
          await part.writeAsBytes(box.concatenation(), flush: true);
          try {
            await _publish(part.path, file.path);
          } on FileSystemException {
            if (!await file.exists()) rethrow;
            if (await _verified(file, id, aad) == null) {
              damaged = true;
              continue;
            }
          } finally {
            if (await part.exists()) await part.delete();
          }
        } else if (await _verified(
              File(p.join(directory.path, '$id.op')),
              id,
              aad,
            ) ==
            null) {
          damaged = true;
          continue;
        }
        _db.execute('UPDATE blocks SET published=1 WHERE id=?', [id]);
        _pendingNotice.add(id);
        if (_pendingNotice.length > _noticeLimit) {
          _pendingNotice.remove(_pendingNotice.first);
        }
      }
      if (_pendingNotice.isNotEmpty) await _announce();
      if (!localFailure && !paused) {
        exchangeVerified = !damaged;
        _setStatus(
          damaged
              ? '一部の更新を検証できません。端末内の履歴を保持して再試行します。'
              : '共有フォルダーへ保存済み・他端末の受信を待機',
        );
      }
    } catch (error) {
      if (!localFailure) {
        _setStatus(
          error is SecretBoxAuthenticationError || error is FormatException
              ? '更新データを検証できません。元の履歴を保持して再試行します。'
              : '共有先に接続できません・端末内に保存して自動再試行します',
        );
      }
    }
  }

  int _seenRow = 0;

  // This small index is advisory. Full directory scans still recover every
  // immutable operation after offline editing, concurrent writes or damage.
  Future<bool> _regularFile(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.file) return true;
    if (type != FileSystemEntityType.link || !Platform.isWindows) return false;
    try {
      await Link(file.path).target();
    } on FileSystemException catch (error) {
      return error.osError?.errorCode == 4390 && await file.exists();
    }
    return false;
  }

  List<int> get _noticeAad => utf8.encode('TNote/1/$room/recent-index');

  Future<List<String>> _readNotice() async {
    try {
      final file = _notice;
      if (!await _regularFile(file)) return [];
      final handle = await file.open();
      late final Uint8List bytes;
      try {
        // A damaged or unrelated file must never cause an unbounded read.
        const limit = _noticeLimit * 65 + 28;
        bytes = await handle.read(limit + 1);
        if (bytes.length < 28 || bytes.length > limit) return [];
      } finally {
        await handle.close();
      }
      final plain = await _cipher.decrypt(
        SecretBox.fromConcatenation(bytes, nonceLength: 12, macLength: 16),
        secretKey: _key,
        aad: _noticeAad,
      );
      return ascii
          .decode(plain)
          .split('\n')
          .where((id) => _name.hasMatch('$id.op'))
          .toList();
    } on FileSystemException {
      return [];
    } on SecretBoxAuthenticationError {
      return [];
    } on FormatException {
      return [];
    }
  }

  Future<void> _announce() async {
    try {
      final seen = await _readNotice();
      final newest = _db
          .select(
            'SELECT id FROM blocks WHERE published=1 ORDER BY rowid DESC LIMIT ?',
            [_noticeLimit],
          )
          .map((row) => row['id'] as String)
          .toList();
      final ids = {
        ..._pendingNotice.toList().reversed,
        ...seen.reversed,
        ...newest,
      }.take(_noticeLimit);
      final encrypted = await _cipher.encrypt(
        ascii.encode(ids.toList().reversed.join('\n')),
        secretKey: _key,
        aad: _noticeAad,
      );
      final random = Random.secure();
      final suffix = base64UrlEncode(
        List.generate(12, (_) => random.nextInt(256)),
      );
      final part = File(p.join(directory.path, 'notice-$suffix.part'));
      await part.create(exclusive: true);
      try {
        await part.writeAsBytes(encrypted.concatenation(), flush: true);
        await part.rename(_notice.path);
        _pendingNotice.clear();
      } finally {
        if (await part.exists()) await part.delete();
      }
    } on FileSystemException {
      // The operation itself is durable. Retry this hint on the next poll.
    }
  }

  Future<bool> authenticBlock(File file, String name) async {
    if (!_name.hasMatch(name) || _closed) return false;
    return await _verified(file, name.substring(0, 64), utf8.encode('TNote/1/$room')) != null;
  }

  Future<Uint8List?> _verified(File file, String id, List<int> aad) async {
    final length = await file.length();
    if (length < 28 || length > 128 * 1024 * 1024) return null;
    final box = SecretBox.fromConcatenation(
      await file.readAsBytes(),
      nonceLength: 12,
      macLength: 16,
    );
    try {
      final data = Uint8List.fromList(
        await _cipher.decrypt(box, secretKey: _key, aad: aad),
      );
      return hashes.sha256.convert(data).toString() == id ? data : null;
    } on SecretBoxAuthenticationError {
      return null;
    }
  }

  List<({int sequence, DateTime time})> get history => [
    for (final row in _db.select(
      'SELECT seq,at FROM history ORDER BY seq DESC LIMIT 100',
    ))
      (
        sequence: row['seq'] as int,
        time: DateTime.fromMillisecondsSinceEpoch((row['at'] as int) * 1000),
      ),
  ];

  StoredWorkspace restoreAt(int sequence) {
    final copy = CollaborationReplica();
    try {
      for (final row in _db.select(
        'SELECT data FROM blocks WHERE rowid <= ? ORDER BY rowid',
        [sequence],
      )) {
        copy.receive(row['data'] as Uint8List);
      }
      return copy.workspace();
    } finally {
      copy.close();
    }
  }

  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _hint?.cancel();
    await _watch?.cancel();
    await _sync;
    replica.close();
    _db.close();
    onStatus = null;
    onReceive = null;
  }
}
