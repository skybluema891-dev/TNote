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
  const DriveDocument(this.id, this.scope, this.room, this.source);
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
    return DriveDocument(id, scope, room, file);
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
  Timer? _next;
  bool _busy = false, _stopped = false, _foreground = true;
  bool get _active =>
      !_stopped && _foreground && !session.paused && !session.localFailure;
  void start() {
    WidgetsBinding.instance.addObserver(this);
    unawaited(_tick());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _next?.cancel();
    if (_foreground) unawaited(_tick());
  }

  void dispose() {
    _stopped = true;
    _next?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    status.dispose();
  }

  void markPending() => _report('端末に保存済み・MA Driveに同期待ち');

  void _report(String text) {
    if (!_stopped) status.value = text;
  }

  Future<void> _tick() async {
    if (_busy || _stopped || !_foreground) return;
    _busy = true;
    var delay = 450;
    try {
      if (_active) await exchange();
    } on PlatformException catch (e) {
      delay = 2300;
      _report(
        e.code == 'renew'
            ? '端末に保存済み・MA Driveで文書を開き直してください'
            : '端末に保存済み・MA Driveの再接続待ち',
      );
    } catch (_) {
      delay = 2300;
      _report('MA Driveの同期を再試行中・端末に保持');
    } finally {
      _busy = false;
      if (!_stopped && _foreground) {
        _next = Timer(Duration(milliseconds: delay), _tick);
      }
    }
  }

  Future<Map<String, dynamic>> _call(Map<String, dynamic> data) {
    if (!_active || session.room != doc.room) throw StateError('同期を停止中');
    return post({'scope': doc.scope, 'room': doc.room, ...data});
  }

  Future<void> exchange() async {
    if (!_active) return;
    await session.sync();
    while (_active) {
      final page = await _call({'action': 'list', 'cursor': _cursor});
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
          final out = await stage.open(mode: FileMode.write);
          try {
            for (int offset = 0; offset < size; offset += chunk) {
              _report(
                'MA Drive 受信中 $done / ${entries.length} ・ $offset / $size B',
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
    final revision = session.localRevision;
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
      final input = await item.open();
      try {
        for (int offset = 0; offset < size; offset += chunk) {
          _report('MA Drive 送信中 ・ $offset / $size B');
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
      _report('MA Drive・同期済み');
    }
  }
}
