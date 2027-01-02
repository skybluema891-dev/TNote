import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import 'collaboration_session.dart';

typedef DrivePost = Future<Map<String, dynamic>> Function(Map<String, dynamic>);

/// A URL is only a selector. No arbitrary file, endpoint or credential is
/// accepted from it. Resolve the App Group again after every app update.
class DriveDocument {
  const DriveDocument(
    this.id,
    this.scope,
    this.room,
    this.source, {
    this.operations = const {},
    this.timing = const {},
  });
  final Set<String> operations;
  final Map<String, int> timing;

  void checkApplied(CollaborationSession session) {
    if (room != session.room ||
        !operations.every(session.appliedBlock) ||
        (!session.paused && !session.exchangeVerified)) {
      throw const FormatException('操作履歴を検証できません。端末の編集を保持しています。');
    }
  }

  Future<int?> expiry() =>
      channel.invokeMethod<int>('driveExpiry', {'id': id, 'scope': scope});

  // Local diagnostics only. Never record the path, name, URL, scope or body.
  Future<void> recordOpen(Directory support, int received, int ready) async {
    final tap = timing['tap'];
    if (tap == null ||
        tap > received ||
        received - tap > 300000 ||
        ready < received) {
      return;
    }
    try {
      final file = File(p.join(support.path, 'drive-open.json'));
      final rows = <dynamic>[];
      if (await file.exists() && await file.length() < 65536) {
        rows.addAll(jsonDecode(await file.readAsString()) as List);
      }
      if (rows.isNotEmpty && rows.last['tap'] == tap) return;
      rows.add({
        ...timing,
        'received': received,
        'ready': ready,
        'totalMs': ready - tap,
      });
      await file.writeAsString(
        jsonEncode(rows.skip(rows.length > 20 ? rows.length - 20 : 0).toList()),
      );
    } catch (_) {
      // Diagnostics must never hold up an edit or change the outbox.
    }
  }

  final String id, scope, room;
  final File source;
  static const channel = MethodChannel('com.tnote.app/documents');
  static const prefix = 'tnote://drive/';
  static final _id = RegExp(r'^[a-f0-9]{64}$');

  static Future<void> choose() async {
    if (await channel.invokeMethod<bool>('driveOpen') != true) {
      throw const FormatException('MA Driveのインストールとバージョンを確認してください。');
    }
  }

  static Future<void> request(String action, String id) async {
    if (!_id.hasMatch(id) ||
        !const {'resume', 'create'}.contains(action) ||
        await channel.invokeMethod<bool>('driveRequest', '$action/$id') !=
            true) {
      throw const FormatException(
        '端末内の内容は保持しています。MA Driveのインストールとバージョンを確認してください。',
      );
    }
  }

  Future<void> reconnect() => request('resume', id);

  static Future<DriveDocument> resolve(String url, {Directory? root}) async {
    const error = FormatException('MA Driveから文書を選び直してください。');
    if (!url.startsWith(prefix)) throw error;
    final id = url.substring(prefix.length);
    if (!_id.hasMatch(id)) throw error;
    final base = root?.path ?? await channel.invokeMethod<String>('driveRoot');
    if (base == null) throw error;
    final folder = p.join(base, id);
    if (await FileSystemEntity.type(folder, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw error;
    }
    final info = jsonDecode(
      await File(p.join(folder, 'document.json')).readAsString(),
    );
    final name = info['name'], scope = info['scope'], room = info['room'];
    if (name is! String ||
        name != p.basename(name) ||
        !name.toLowerCase().endsWith('.tnote') ||
        room is! String ||
        !_id.hasMatch(room) ||
        scope is! String ||
        !RegExp(r'^[0-9a-f]{32}\.[0-9a-f]{32}$').hasMatch(scope)) {
      throw error;
    }
    final file = File(p.join(folder, name));
    for (final path in [file.path, '${file.path}.collaboration.json']) {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw error;
      }
    }
    final sidecar = jsonDecode(
      await File('${file.path}.collaboration.json').readAsString(),
    );
    if (sidecar['room'] != room ||
        sidecar['format'] != 'TNote automatic collaboration v2') {
      throw error;
    }
    final names = info['operations'];
    final timing = info['timing'];
    final operations = <String>{};
    if (names != null) {
      if (names is! List || names.isEmpty) throw error;
      final directory = p.join(folder, 'TNote-$room');
      if (await FileSystemEntity.type(directory, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw error;
      }
      for (final entry in names) {
        if (entry is! String ||
            !DriveSync._op.hasMatch(entry) ||
            !operations.add(entry)) {
          throw error;
        }
      }
      final files = await Directory(directory)
          .list(followLinks: false)
          .where((entity) => entity is File)
          .map((entity) => p.basename(entity.path))
          .toSet();
      if (!files.containsAll(operations)) throw error;
    }
    return DriveDocument(
      id,
      scope,
      room,
      file,
      operations: operations,
      timing: {
        if (timing is Map)
          for (final name in const [
            'tap',
            'open',
            'local',
            'verified',
            'prepared',
            'grant',
            'originalMs',
            'parallelLinkMs',
            'pairMs',
            'scoped',
            'inventoryMs',
            'sidecarMs',
            'discoveredMs',
            'coreMs',
            'hostUs',
            'bytes',
            'blocks',
            'indexMs',
            'fetchMs',
            'verifyMs',
            'retry',
            'handoff',
          ])
            if (timing[name] is int) name: timing[name] as int,
      },
    );
  }

  Future<Map<String, dynamic>> post(Map<String, dynamic> body) async {
    final result = await channel.invokeMethod<Uint8List>('drivePost', {
      'id': id,
      'body': Uint8List.fromList(utf8.encode(jsonEncode(body))),
    });
    return jsonDecode(utf8.decode(result!)) as Map<String, dynamic>;
  }
}

/// The original TNote exchange remains the only outbox. Restart from the
/// beginning of the Host journal after relaunch, never trust a volatile ack.
class DriveSync with WidgetsBindingObserver {
  DriveSync(this.session, this.doc, {DrivePost? transport})
    : post = transport ?? doc.post;
  final DriveDocument doc;
  final CollaborationSession session;
  final DrivePost post;
  final status = ValueNotifier('MA Driveに接続中…');
  final _received = <String>{};
  static final _op = RegExp(r'^[0-9a-f]{64}\.op$');
  static const chunk = 4194304;
  int _cursor = 0;
  int? _confirmedRevision;

  /// Switching away stops this document's foreground transport. Only allow
  /// it after the Host has acknowledged this exact revision.
  bool get canSwitchDocument =>
      !_stopped && !session.paused && !session.publicationPending &&
      _confirmedRevision == session.localRevision;
  Timer? _next;
  bool _busy = false, _stopped = false, _foreground = true;
  bool get _active =>
      !_stopped && _foreground && !session.paused && !session.localFailure;
  void start() {
    WidgetsBinding.instance.addObserver(this);
    if (session.paused) pauseChanged();
    unawaited(_tick());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _next?.cancel();
    if (_foreground) refresh();
  }

  void dispose() {
    _stopped = true;
    _next?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    status.dispose();
  }

  bool needsConnection = false;
  bool _blocked = false, _requested = false;
  int? _until;
  DateTime? _nextCheck;
  static bool renewalDue(int until, DateTime now) =>
      until <= now.add(const Duration(minutes: 10)).millisecondsSinceEpoch;

  void refresh() {
    if (_stopped) return;
    _next?.cancel();
    _nextCheck = null;
    _blocked = false;
    if (_busy) {
      _requested = true;
    } else {
      unawaited(_tick());
    }
  }

  // Stop before a request can reach a slightly faster Host after expiry.
  // Read the grant again at that boundary in case MA Drive has renewed it.
  static bool stopForExpiry(int until, DateTime now) =>
      until <= now.millisecondsSinceEpoch + 3000;

  Future<void> _checkGrant() async {
    if (!Platform.isIOS) return;
    final now = DateTime.now();
    if (_nextCheck?.isAfter(now) == true && _until != null &&
        !stopForExpiry(_until!, now)) {
      return;
    }
    final end = await doc.expiry();
    if (end == null) throw PlatformException(code: 'unregistered');
    if (stopForExpiry(end, DateTime.now())) {
      throw PlatformException(code: 'renew');
    }
    _until = end;
    _nextCheck = now.add(const Duration(seconds: 30));
  }

  void pauseChanged() {
    if (_stopped) return;
    status.value = session.paused
        ? '通信を一時停止中・端末内に保存済み'
        : '端末に保存済み・MA Driveに同期待ち';
  }

  void markPending() {
    if (!needsConnection) _report('端末に保存済み・MA Driveに同期待ち');
  }

  static String failureMessage(String code) => switch (code) {
    'renew' => '文書の有効期限のため同期を停止。再接続で更新',
    'denied' => 'アクセス拒否。MA Driveで登録・権限を確認',
    'unregistered' => '文書の許可がありません。MA Driveで登録を確認',
    'locked' => '端末のロック解除後に再接続',
    _ => '未接続・自動再試行中',
  };

  static String progress(String action, int bytes, int total, int elapsedMs) {
    final ratio = 100 * bytes ~/ total;
    final base = '$action $ratio% ・ $bytes / $total B';
    if (elapsedMs < 300 || bytes == 0 || bytes >= total) return base;
    final rate = (1000 * bytes / elapsedMs);
    return '$base ・ ${rate.round()} B/s ・ 残り約${((total - bytes) / rate).ceil()}秒';
  }

  void _report(String text) {
    if (!_stopped && !session.paused) status.value = text;
  }

  Future<void> _tick() async {
    if (_busy || _stopped || !_foreground) return;
    _busy = true;
    var delay = 450;
    try {
      if (_active && !_blocked) {
        await _checkGrant();
        await exchange();
      }
    } on PlatformException catch (e) {
      delay = 2300;
      needsConnection = true;
      _blocked = const {'unregistered', 'denied', 'renew'}.contains(e.code);
      _report('端末に保存済み・${failureMessage(e.code)}');
    } catch (_) {
      delay = 2300;
      _report('MA Driveの同期を再試行中・端末に保持');
    } finally {
      _busy = false;
      if (!_stopped && _foreground) {
        if (_requested) {
          _requested = false;
          refresh();
        } else if (!_blocked) {
          _next = Timer(Duration(milliseconds: delay), _tick);
        }
      }
    }
  }

  Future<Map<String, dynamic>> _call(Map<String, dynamic> data) async {
    // A multi-part exchange can span the entire remaining grant.
    if (Platform.isIOS && _until != null &&
        stopForExpiry(_until!, DateTime.now())) {
      await _checkGrant();
    }
    if (!_active || session.room != doc.room) throw StateError('同期を停止中');
    return post({'scope': doc.scope, 'room': doc.room, ...data});
  }

  Future<void> exchange() async {
    if (!_active) return;
    final revision = session.localRevision;
    await session.sync();
    while (_active) {
      final page = await _call({'action': 'list', 'cursor': _cursor});
      needsConnection = false;
      final next = page['cursor'] as int;
      final entries = page['blocks'] as List;
      if (next < _cursor ||
          (page['more'] == true && next <= _cursor) ||
          entries.length > 64) {
        throw const FormatException('同期位置が不正です');
      }
      var done = 0;
      for (final entry in entries) {
        if (!_active) return;
        final name = entry['name'] as String;
        final size = entry['size'] as int;
        if (!_op.hasMatch(name) || size < 28 || size > 128 << 20) {
          throw const FormatException('不正な操作です');
        }
        final file = File(p.join(session.directory.path, name));
        done++;
        // A seed can be encrypted with different nonces on two devices.
        if (!await file.exists()) {
          final stage = File('${file.path}.drive-part');
          final clock = Stopwatch()..start();
          final out = await stage.open(mode: FileMode.write);
          try {
            for (int offset = 0; offset < size; offset += chunk) {
              _report(
                progress(
                  '受信 $done / ${entries.length}',
                  offset,
                  size,
                  clock.elapsedMilliseconds,
                ),
              );
              final data = await _call({
                'action': 'read',
                'size': size,
                'name': name,
                'id': entry['id'],
                'index': offset ~/ chunk,
              });
              final bytes = base64Decode(data['data'] as String);
              if (bytes.length != (size - offset).clamp(0, chunk)) {
                throw const FormatException('転送が中断しました');
              }
              await out.writeFrom(bytes);
            }
            await out.flush();
          } finally {
            await out.close();
          }
          if (!_active) return;
          if ((await sha256.bind(stage.openRead()).first).toString() !=
                  entry['hash'] ||
              !await session.authenticBlock(stage, name)) {
            throw const FormatException('編集履歴を検証できません');
          }
          if (!await file.exists()) await stage.rename(file.path);
        }
        if (!await session.authenticBlock(file, name)) {
          throw const FormatException('編集履歴を確認してください');
        }
        _received.add(name);
      }
      _cursor = next;
      if (entries.isNotEmpty && _active) await session.sync();
      if (page['more'] != true) break;
    }
    if (!_active) return;
    await for (final item in session.directory.list(followLinks: false)) {
      if (!_active) return;
      final name = p.basename(item.path);
      if (item is! File || !_op.hasMatch(name) || _received.contains(name)) {
        continue;
      }
      if (!await session.authenticBlock(item, name)) {
        throw const FormatException('編集履歴が不正です');
      }
      final hash = (await sha256.bind(item.openRead()).first).toString();
      final size = await item.length();
      final clock = Stopwatch()..start();
      final input = await item.open();
      try {
        for (int offset = 0; offset < size; offset += chunk) {
          _report(progress('送信', offset, size, clock.elapsedMilliseconds));
          final data = await _call({
            'action': 'write',
            'name': name,
            'size': size,
            'hash': hash,
            'index': offset ~/ chunk,
            'data': base64Encode(await input.read(chunk)),
          });
          if (data['stored'] == true) {
            _received.add(name);
            break;
          }
        }
        if (!_received.contains(name)) throw const FormatException('未送信');
      } finally {
        await input.close();
      }
    }
    if (!_active) return;
    if (revision != session.localRevision || session.publicationPending) {
      markPending();
    } else if (!session.exchangeVerified) {
      _report(session.status);
    } else {
      _confirmedRevision = revision;
      if (_until != null && renewalDue(_until!, DateTime.now())) {
        needsConnection = true;
        _report('同期済み・権限の期限が近づいています。再接続で更新');
      } else {
        _report('MA Drive・同期済み');
      }
    }
  }
}
