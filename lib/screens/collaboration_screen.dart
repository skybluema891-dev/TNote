import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:loro_crdt/loro_crdt.dart' as loro;
import 'package:path/path.dart' as p;

import '../models/document.dart';
import '../models/editor_position.dart';
import '../services/app_storage.dart';
import '../services/automatic_collaboration.dart';
import '../services/collaboration_keys.dart';
import '../services/collaboration_link.dart';
import '../services/collaboration_session.dart';
import '../services/drive_document.dart';
import '../services/directory_access_service.dart';
import '../services/document_store.dart';
import '../services/file_service.dart';
import '../widgets/note_editor.dart';
import '../widgets/document_search.dart';

class _CancelledKeyRequest implements Exception {}

class CollaborationScreen extends StatefulWidget {
  const CollaborationScreen({
    super.key,
    required this.support,
    required this.fontSize,
    this.legacyPath,
    this.openLink,
    this.onOpened,
    this.onGuide,
    this.onSettings,
  });
  final Directory support;
  final double fontSize;
  final String? legacyPath;
  final Map<String, dynamic>? openLink;
  final ValueChanged<String>? onOpened;
  final Future<void> Function()? onGuide;
  final Future<void> Function()? onSettings;
  @override
  State<CollaborationScreen> createState() => CollaborationScreenState();
}

class CollaborationScreenState extends State<CollaborationScreen> with WidgetsBindingObserver {
  EditorPosition? _restored;
  String? _restoredTab;
  Timer? _positionTimer;
  String? _lastPosition;
  bool _savingPosition=false;

  Future<void> _rememberPosition() async {
    final doc=_drive?.doc;
    final editor=_editor.currentState;
    if (doc==null || editor==null || _model?.id!=_tab || _savingPosition ||
        editor.inputInProgress || _tab==null || _title==null) { return; }
    _savingPosition=true;
    try {
      final value=jsonEncode({'room':doc.room,'title':_title,'tab':_tab,
        'position':editor.position.toJson()});
      if (value!=_lastPosition) {
        await appPreferences().setString('drive.position.${doc.id}',value);
        _lastPosition=value;
      }
    } catch (_) {
      // A view preference is independent of the durable edit log.
    } finally {
      _savingPosition=false;
    }
  }

  Future<void> _restorePosition(DriveDocument doc) async {
    try {
      final raw=await appPreferences().getString('drive.position.${doc.id}');
      if(raw==null || !mounted)return;
      final value=jsonDecode(raw);
      if(value['room']!=doc.room)return;
      final position=EditorPosition.fromJson(value['position']);
      _title=value['title'] as String;
      _tab=_restoredTab=value['tab'] as String;
      _restored=position;
    } catch (_) {
      // Fall back to the document's active tab.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state!=AppLifecycleState.resumed) unawaited(_rememberPosition());
  }

  bool get canSwitchDrive =>
      mounted && safeToClose && _drive?.canSwitchDocument == true &&
      ModalRoute.of(context)?.isCurrent == true;

  Future<bool> prepareDriveSwitch() async {
    if (!canSwitchDrive) return false;
    await _rememberPosition();
    return canSwitchDrive;
  }

  Future<void> _reconnect() async {
    if(_editor.currentState?.inputInProgress==true) {
      throw StateError('変換を確定してから再接続してください。');
    }
    await _rememberPosition();
    if (mounted) await _drive!.doc.reconnect();
  }

  void refreshDrive(DriveDocument doc, int received) {
    final sync=_drive;
    if(sync==null || sync.doc.id!=doc.id || sync.doc.room!=doc.room ||
        sync.doc.scope!=doc.scope) { return; }
    sync.refresh();
    unawaited(_verifyReturn(doc,received));
  }

  Future<void> _verifyReturn(DriveDocument doc,int received) async {
    final session=_session!;
    if(session.paused || !safeToClose) return;
    await session.sync();
    if(!mounted || session.localFailure || !session.exchangeVerified ||
        !doc.operations.every(session.appliedBlock)) { return; }
    _recordReady(doc,received);
  }

  // One duration for the first editable Windows frame. No name, path,
  // document identifier or editor contents go into the measurement.
  static bool _measuredLaunch = false;

  void _recordWindowsLaunch(CollaborationSession session) {
    if (_measuredLaunch) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_measuredLaunch || !mounted || !identical(_session, session) ||
          !safeToClose || _editor.currentState == null || session.paused) {
        return;
      }
      _measuredLaunch = true;
      try {
        const channel = MethodChannel('tnote/windows_installation');
        final ms = await channel.invokeMethod<int>('processAgeMs');
        if (ms == null || ms < 0 || ms > 60000) return;
        await appPreferences().setInt('windows.editorFirstFrameMs', ms);
      } catch (_) {
        // Diagnostics must never delay or prevent editing.
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _recordReady(DriveDocument doc,int received) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if(mounted && safeToClose && _editor.currentState!=null && _session?.paused==false) {
        unawaited(doc.recordOpen(widget.support,received,DateTime.now().millisecondsSinceEpoch));
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  var _editor = GlobalKey<NoteEditorState>();
  final _vault = const CollaborationKeys();
  CollaborationSession? _session;
  DriveSync? _drive;
  String? _activeCode;
  String _displayName = '共同編集';
  final _titleScroll = ScrollController();
  final _tabScroll = ScrollController();
  late String _pausePreference;
  List<Map<String, dynamic>> _rooms = [];
  String? _title, _tab;
  NoteTab? _model;
  loro.LoroSubscription? _textEvents;
  bool _busy = false;
  String? _error;
  bool _storageBlocked = false;
  final _status = ValueNotifier<String>('');

  bool get safeToClose =>
      !_busy &&
      _session?.localFailure != true &&
      _editor.currentState?.inputInProgress != true;
  Directory get _cache =>
      Directory(p.join(widget.support.path, 'collaboration-v1'));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadRooms();
  }

  Future<void> _loadRooms() async {
    final raw = await appPreferences().getString('collaboration.rooms.v1');
    if (raw != null && mounted) {
      setState(
        () => _rooms = (jsonDecode(raw) as List).cast<Map<String, dynamic>>(),
      );
    }
    final link = widget.openLink;
    if (link != null && mounted) await _run(() => _open(saved: link));
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await work();
    } on _CancelledKeyRequest {
      return;
    } catch (e) {
      final message = switch (e) {
        FormatException() => e.message,
        StateError() => e.message,
        PlatformException()
            when e.code == 'login_keychain' || e.code == 'key_access' =>
          'キーチェーンで参加キーへのアクセスを確認できませんでした。',
        _ => '処理を完了できませんでした。保存先へのアクセス権と空き容量を確認してください。',
      };
      if (mounted) setState(() => _error = message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _ask(
    String label, {
    String value = '',
    bool secret = false,
    String? room,
  }) async {
    var input = value;
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(label),
        content: TextFormField(
          initialValue: value,
          autofocus: true,
          obscureText: secret,
          autocorrect: false,
          enableSuggestions: !secret,
          onChanged: (s) => input = s,
          onFieldSubmitted: (s) => Navigator.pop(ctx, s.trim()),
        ),
        actions: [
          if (Platform.isWindows && room != null)
            TextButton(
              onPressed: () async {
                final file = await openFile(
                  acceptedTypeGroups: [
                    const XTypeGroup(
                      label: '移行時の参加情報',
                      extensions: ['tnote-join'],
                    ),
                  ],
                );
                if (file == null || !ctx.mounted) return;
                try {
                  final key = await _vault.openEnrollment(
                    File(file.path),
                    room,
                  );
                  if (ctx.mounted) Navigator.pop(ctx, key);
                } catch (error) {
                  if (!ctx.mounted) return;
                  final reason = switch (error) {
                    FileSystemException() => 'ファイルを読み取れません。端末内にある参加情報を選んでください。',
                    PlatformException() => '移行を行ったWindowsユーザーで参加情報を開いてください。',
                    FormatException() => 'この共同メモに対応する参加情報を選んでください。',
                    _ => '参加情報を読み込めませんでした。TNoteのバージョンを確認してください。',
                  };
                  await showDialog<void>(
                    context: ctx,
                    builder: (warning) => AlertDialog(
                      title: const Text('参加情報を使用できません'),
                      content: Text(reason),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(warning),
                          child: const Text('閉じる'),
                        ),
                      ],
                    ),
                  );
                }
              },
              child: const Text('移行時の参加情報を使う'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, input.trim()),
            child: const Text('決定'),
          ),
        ],
      ),
    );
  }

  Future<void> _showKey(String key) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('他の端末で参加するためのキー'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'このキーを安全な場所に控えてください。ご自身の別端末で「参加」を選び、同じ共有フォルダーとこのキーを指定します。',
          ),
          const SizedBox(height: 12),
          SelectableText(key),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('閉じる'),
        ),
      ],
    ),
  );

  Future<String?> _readKey(String account, {required bool canEnterKey}) async {
    try {
      return await _vault.read(key: account);
    } on PlatformException catch (error) {
      if (error.code != 'key_access') {
        if (canEnterKey) return null;
        rethrow;
      }
    }
    if (!mounted) throw _CancelledKeyRequest();
    final answer = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保存した参加キーを使いますか？'),
        content: const Text('このバージョンのTNoteで参加キーを使うには、Macのログインキーチェーンで許可してください。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('キャンセル'),
          ),
          if (canEnterKey)
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('参加キーを入力'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('キーチェーンを開く'),
          ),
        ],
      ),
    );
    if (answer == null) throw _CancelledKeyRequest();
    return answer ? _vault.read(key: account, requestAccess: true) : null;
  }

  Future<void> _open({bool create = false, Map<String, dynamic>? saved}) async {
    final path =
        saved?['path'] as String? ??
        await getDirectoryPath(confirmButtonText: '共有フォルダーを選択');
    if (path == null || !mounted) return;
    if (saved == null &&
        !await DirectoryAccessService().ensureForFile(
          p.join(path, 'TNote-room'),
        )) {
      return;
    }
    if (!mounted) return;
    String? code;
    String? sourceFingerprint;
    if (create && widget.legacyPath != null) {
      final source = widget.legacyPath!;
      sourceFingerprint = await DocumentStore().currentFingerprint(source);
      final existing = CollaborationLink.fileFor(
        Directory(path),
        p.basenameWithoutExtension(source),
        sourceFingerprint,
      );
      if (await existing.exists()) {
        final id = await CollaborationLink.read(existing.path);
        if (id == null) throw StateError('同名ファイルが既にあります。');
        await _open(saved: {'id': id, 'path': path});
        return;
      }
    }
    if (create) {
      if (sourceFingerprint != null) {
        code = await _readKey(
          'tnote-import-$sourceFingerprint',
          canEnterKey: false,
        );
      }
      code ??= CollaborationSession.newKey();
      if (sourceFingerprint != null) {
        await _vault.write(key: 'tnote-import-$sourceFingerprint', value: code);
      }
    } else {
      if (saved != null) {
        code = saved['autoCode'] as String?;
        final automaticSource = saved['autoSourcePath'] as String?;
        if (code == null && automaticSource != null) {
          final original = await AutomaticCollaboration.openOffline(
            source: File(automaticSource),
            support: widget.support,
          );
          if (original == null || original.room != saved['id'] ||
              original.cacheScope != saved['autoCacheScope']) {
            throw StateError('端末内の控えを確認できません。共有先の元のファイルを開いてください。');
          }
          code = original.key;
        }
        code ??= await _readKey('tnote-room-${saved['id']}', canEnterKey: true);
      }
      if (!mounted) return;
      code ??= await _ask(
        '参加キーを入力',
        secret: true,
        room: saved?['id'] as String?,
      );
    }
    if (code == null || !mounted) return;
    final scope = saved?['autoCacheScope'] as String?;
    final session = await CollaborationSession.open(
      support: AutomaticRoom.cacheForScope(_cache, scope),
      exchange: Directory(path),
      code: code,
    );
    session.repairOnWrite = scope != null;
    try {
      final pausePreference = [
        'collaboration.paused',
        session.room,
        ?scope,
      ].join('.');
      if (saved != null && saved['id'] != session.room) {
        throw const FormatException('このメモの参加キーと一致しません。');
      }
      String name;
      if (create) {
        final source = widget.legacyPath;
        final StoredWorkspace seed;
        if (source != null) {
          final backup = Directory(
            p.join(_cache.path, 'migration', session.room),
          );
          await backup.create(recursive: true);
          final snapshotPath = p.join(backup.path, 'original.tnote');
          if (!await File(snapshotPath).exists()) {
            await DocumentStore().backupWorkspace(source, snapshotPath);
          }
          if (await DocumentStore().currentFingerprint(source) !=
              sourceFingerprint) {
            throw StateError('取り込み中に元のファイルが更新されました。再度開いてください。');
          }
          seed = await DocumentStore().openWorkspace(snapshotPath);
          name = p.basenameWithoutExtension(source);
        } else {
          if (!mounted) return;
          final answer = await _ask('共同編集メモの名前', value: '共同メモ');
          if (answer == null || answer.isEmpty) return;
          name = answer;
          final first = NoteDocument.create(1)..customName = name;
          seed = StoredWorkspace(
            documents: [first],
            activeDocumentId: first.id,
          );
        }
        await session.createExchange();
        if (session.replica.titles.isEmpty) {
          session.edit((r) {
            r.seed(seed);
            r.document.getMap('workspace')['name'] = name;
          });
        }
        await session.sync();
        await CollaborationLink.create(
          Directory(path),
          name,
          session.room,
          sourceFingerprint: sourceFingerprint,
        );
        if (!mounted) return;
        await _showKey(code);
      } else {
        session.paused =
            await appPreferences().getBool(pausePreference) ?? false;
        if (session.paused) session.status = '通信を一時停止中・端末内に保存済み';
        await session.sync();
        final imported = saved?['driveDocument'];
        if (imported is DriveDocument) {
          imported.checkApplied(session);
          await _restorePosition(imported);
        }
        // File sync providers can deliver the auto-join association before
        // the first operation block. Retry the initial read automatically.
        if (saved?['autoCode'] != null) {
          for (
            var attempt = 0;
            session.replica.titles.isEmpty && attempt < 20;
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 500));
            if (!mounted) return;
            await session.sync();
          }
        }
        if (session.replica.titles.isEmpty) {
          throw StateError('共同メモを取得できません。共有先、参加キー、作成元の送信状態を確認してください。');
        }
        name =
            saved?['name'] as String? ??
            session.replica.document.getMap('workspace')['name'] as String? ??
            '共同メモ';
      }
      if (!mounted) return;
      String? vaultWarning;
      final automaticSource = saved?['autoSourcePath'] as String?;
      if (automaticSource == null) {
        try {
          await _vault.write(key: 'tnote-room-${session.room}', value: code);
        } catch (_) {
          vaultWarning = 'この端末では参加キーを保存できません。次回は再入力してください。';
        }
      }
      final rooms = [
        {
          'id': session.room,
          'path': path,
          'name': name,
          'autoCacheScope': ?scope,
          'autoSourcePath': ?automaticSource,
        },
        ..._rooms.where(
          (r) => r['id'] != session.room || r['autoCacheScope'] != scope,
        ),
      ];
      await appPreferences().setString(
        'collaboration.rooms.v1',
        jsonEncode(rooms),
      );
      if (!mounted) return;
      setState(() {
        _session = session;
        _activeCode = code;
        _displayName = name;
        _pausePreference = pausePreference;
        _rooms = rooms;
        _error = vaultWarning;
      });
      session.deferReceive = () =>
          _busy || _editor.currentState?.inputInProgress == true;
      session.onReceive = _refresh;
      _status.value = session.status;
      session.onStatus = _storageStatus;
      widget.onOpened?.call(name);
      _refresh();
      session.start();
      if (Platform.isWindows && automaticSource != null) {
        _recordWindowsLaunch(session);
      }
      final document = saved?['driveDocument'];
      if (document is DriveDocument) {
        _drive = DriveSync(session, document)..start();
        _positionTimer=Timer.periodic(const Duration(seconds:2),(_)=>unawaited(_rememberPosition()));
        final received=saved?['driveReceived'];
        if (received is int) _recordReady(document,received);
        setState(() {});
      }
    } finally {
      if (!identical(_session, session)) await session.shutdown();
    }
  }

  void _refresh() {
    if (!mounted) return;
    final r = _session!.replica;
    final titles = r.ids(r.titles);
    if (!titles.contains(_title)) {
      final active = r.document.getMap('workspace')['active'] as String?;
      _title = titles.contains(active) ? active : titles.firstOrNull;
    }
    final tabs = _title == null ? <String>[] : r.ids(r.tabs(_title!));
    if (!tabs.contains(_tab)) {
      final active = _title == null ? null : r.meta(_title!)['active'] as String?;
      _tab = tabs.contains(active) ? active : tabs.firstOrNull;
    }
    if (_tab != null) {
      if (_model?.id != _tab) {
        _textEvents?.unsubscribe();
        if(_restoredTab!=_tab) _restored=null;
        _editor = GlobalKey<NoteEditorState>();
        _model = NoteTab(
          id: _tab!,
          name: r.meta(_tab!)['name'] as String,
          delta: r.content(_tab!),
          createdAt: '',
          updatedAt: '',
        );
        final tab = _tab!;
        _textEvents = r.body(tab).subscribe((batch) {
          if (batch.by != loro.EventTrigger.import) return;
          for (final event in batch.events) {
            final diff = event.diff;
            if (diff is loro.TextDiff) {
              final editor = _editor.currentState;
              if (editor != null) {
                editor.receiveOperations([
                  for (final op in diff.delta) op.toJson(),
                ]);
              } else {
                _model!.delta = r.content(tab);
              }
            }
          }
        });
      }
    } else {
      _textEvents?.unsubscribe();
      _textEvents = null;
      _model = null;
    }
    setState(() {});
  }

  void _storageStatus() {
    if (!mounted) return;
    _status.value = _session!.status;
    if (_drive != null && _session!.publicationPending) {
      _drive!.markPending();
    }
    final failed = _session?.localFailure == true;
    if (mounted && failed != _storageBlocked) {
      setState(() => _storageBlocked = failed);
    }
  }

  Future<void> _structure(bool title, String action, [String? target]) async {
    final session = _session!;
    final r = session.replica;
    final list = title ? r.titles : r.tabs(_title!);
    final id = target ?? (title ? _title : _tab);
    if (action == 'add' || action == 'rename') {
      final name = await _ask(
        action == 'add' ? '名前を入力' : '名前を変更',
        value: action == 'rename' ? r.meta(id!)['name'] as String : '',
      );
      if (name == null || name.isEmpty) return;
      session.edit((r) {
        if (action == 'rename') {
          r.meta(id!)['name'] = name;
          return;
        }
        final next = newId();
        r.add(list, next, name);
        if (title) {
          _title = next;
          _tab = newId();
          r.add(r.tabs(next), _tab!, 'メモ');
        } else {
          _tab = next;
        }
        r.applyText(_tab!, [
          {'insert': '\n'},
        ]);
      });
    } else if (action == 'duplicate' &&
        id != null &&
        r.ids(list).contains(id)) {
      session.edit((r) {
        final names = r.ids(list).map((entry) => r.meta(entry)['name']).toSet();
        final base = '${r.meta(id)['name']} コピー';
        var name = base;
        for (var n = 2; names.contains(name); n++) {
          name = '$base$n';
        }
        final copy = newId();
        r.add(list, copy, name);
        if (title) {
          _title = copy;
          _tab = null;
          for (final source in r.ids(r.tabs(id))) {
            final tab = newId();
            r.add(r.tabs(copy), tab, r.meta(source)['name'] as String);
            r.applyText(tab, r.content(source));
            _tab ??= tab;
          }
        } else {
          r.applyText(copy, r.content(id));
          _tab = copy;
        }
      });
    } else if (action == 'delete' && id != null) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('削除しますか？'),
          content: const Text('他の端末にも反映します。「削除した項目」から復元できます。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('いいえ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('はい'),
            ),
          ],
        ),
      );
      if (yes == true) session.edit((r) => r.meta(id)['deleted'] = true);
    } else if (action == 'restore') {
      final gone = r.ids(list, deleted: true);
      if (!mounted) return;
      final restore = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('削除した項目'),
          children: [
            if (gone.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('削除した項目はありません。'),
              ),
            for (final item in gone)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, item),
                child: Text(r.meta(item)['name'] as String),
              ),
          ],
        ),
      );
      if (restore != null) {
        session.edit((r) => r.meta(restore)['deleted'] = false);
      }
    }
    _refresh();
  }

  Widget _strip(bool title) {
    final r = _session!.replica;
    final list = title ? r.titles : r.tabs(_title!);
    final ids = r.ids(list);
    final scroll = title ? _titleScroll : _tabScroll;
    final label = title ? 'タイトル' : 'タブ';
    void slide(double distance) {
      if (!scroll.hasClients) return;
      final pos = scroll.position;
      scroll.animateTo(
        (pos.pixels + distance).clamp(pos.minScrollExtent, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    }

    Future<void> menu(String id, Offset point) async {
      final overlay =
          Overlay.of(context).context.findRenderObject() as RenderBox;
      final local = overlay.globalToLocal(point);
      final choice = await showMenu<String>(
        context: context,
        position: RelativeRect.fromRect(
          Rect.fromPoints(local, local),
          Offset.zero & overlay.size,
        ),
        items: _tabActions,
      );
      if (choice != null && mounted) {
        await _run(() => _structure(title, choice, id));
      }
    }

    return SizedBox(
      height: 52,
      child: Row(
        children: [
          IconButton(
            tooltip: '左の$labelを表示',
            onPressed: () => slide(-240),
            icon: const Icon(Icons.chevron_left),
          ),
          Expanded(
            child: ReorderableListView.builder(
              scrollController: scroll,
              scrollDirection: Axis.horizontal,
              buildDefaultDragHandles: false,
              itemCount: ids.length,
              onReorderItem: (old, next) {
                if (old == next) return;
                _session!.edit((r) => r.move(list, ids[old], ids[next]));
                _refresh();
              },
              itemBuilder: (ctx, index) {
                final id = ids[index];
                return ReorderableDragStartListener(
                  key: ValueKey(id),
                  index: index,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: 5,
                    ),
                    child: GestureDetector(
                      onSecondaryTapDown: (event) =>
                          menu(id, event.globalPosition),
                      onLongPressStart: (event) =>
                          menu(id, event.globalPosition),
                      child: ChoiceChip(
                        selected: (title ? _title : _tab) == id,
                        label: Text(
                          r.meta(id)['name'] as String,
                          style: title
                              ? const TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                )
                              : null,
                        ),
                        onSelected: (_) {
                          if (title) {
                            _title = id;
                          } else {
                            _tab = id;
                          }
                          _refresh();
                        },
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          IconButton(
            tooltip: '右の$labelを表示',
            onPressed: () => slide(240),
            icon: const Icon(Icons.chevron_right),
          ),
          IconButton(
            tooltip: title ? 'タイトルを追加' : 'タブを追加',
            icon: const Icon(Icons.add),
            onPressed: () => _run(() => _structure(title, 'add')),
          ),
          PopupMenuButton<String>(
            tooltip: title ? 'タイトルの操作' : 'タブの操作',
            onSelected: (s) => _run(() => _structure(title, s)),
            itemBuilder: (_) => [
              if (ids.isNotEmpty) ..._tabActions,
              const PopupMenuItem(value: 'restore', child: Text('削除した項目')),
            ],
          ),
        ],
      ),
    );
  }

  static const _tabActions = [
    PopupMenuItem(value: 'rename', child: Text('名前を変更')),
    PopupMenuItem(value: 'duplicate', child: Text('複製')),
    PopupMenuItem(value: 'delete', child: Text('削除')),
  ];

  Future<void> _search() async {
    final session = _session;
    if (session == null || _model == null) return;
    final doc = session.replica.workspace().documents.firstWhere(
      (d) => d.id == _title,
    );
    doc.activeTabId = _tab!;
    final result = await showDocumentSearch(context, doc);
    if (!mounted || result == null) return;
    _tab = result.hit.tab.id;
    _refresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tab == result.hit.tab.id) {
        _editor.currentState?.revealMatch(result.hit.position, result.length);
      }
    });
  }

  Future<void> _export({int? sequence}) async {
    final room = sequence == null
        ? _session!.replica.workspace()
        : _session!.restoreAt(sequence);
    final path = await FileService().pickSave('共同メモの控え', null);
    if (path != null) {
      await DocumentStore().saveWorkspace(
        room.documents,
        room.activeDocumentId,
        path,
        create: true,
      );
    }
  }

  Future<void> _history() async {
    final seq = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('復元する時点を選択'),
        children: [
          for (final step in _session!.history)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, step.sequence),
              child: Text(
                '${step.time.toString().split('.').first}　変更 ${step.sequence}',
              ),
            ),
        ],
      ),
    );
    if (seq != null) await _export(sequence: seq);
  }

  Future<void> _pause() async {
    final s = _session!;
    await appPreferences().setBool(_pausePreference, !s.paused);
    if (!mounted) return;
    setState(() {
      s.paused = !s.paused;
      s.status = s.paused ? '通信を一時停止中・端末内に保存済み' : '端末内に保存済み・同期待ち';
      _drive?.pauseChanged();
    });
    await s.sync();
  }

  @override
  void dispose() {
    _positionTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _drive?.dispose();
    _titleScroll.dispose();
    _tabScroll.dispose();
    _textEvents?.unsubscribe();
    final s = _session;
    if (s != null) {
      s.onStatus = null;
      s.onReceive = null;
      unawaited(s.shutdown());
    }
    _status.dispose();
    super.dispose();
  }

  bool _smallKeyboard(BuildContext context) => Platform.isIOS &&
      MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom < 350;

  @override
  Widget build(BuildContext context) {
    final s = _session;
    final mac = Platform.isMacOS || Platform.isIOS;
    final typing = Platform.isIOS && MediaQuery.viewInsetsOf(context).bottom > 0;
    // Leave room for several lines of text above the Japanese candidate bar.
    final compact = typing &&
        MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom < 480;
    return CallbackShortcuts(
      bindings: {
        SingleActivator(
          LogicalKeyboardKey.keyF,
          control: !mac,
          meta: mac,
        ): () =>
            _run(_search),
        if (s != null)
          SingleActivator(
            LogicalKeyboardKey.keyS,
            control: !mac,
            meta: mac,
          ): () =>
              _run(s.sync),
        if (s != null)
          SingleActivator(
            LogicalKeyboardKey.keyS,
            control: !mac,
            meta: mac,
            shift: true,
          ): () =>
              _run(_export),
      },
      child: PopScope(
        canPop: safeToClose,
        child: Scaffold(
          appBar: AppBar(
            title: Text(
              _displayName,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700),
            ),
            actions: [
              if (s != null) ...[
                if (typing)
                  IconButton(
                    tooltip: 'キーボードを閉じる',
                    icon: const Icon(Icons.keyboard_hide_outlined),
                    onPressed: () => FocusScope.of(context).unfocus(),
                  ),
                IconButton(
                  tooltip: '検索',
                  icon: const Icon(Icons.search),
                  onPressed: () => _run(_search),
                ),
                IconButton(
                  tooltip: '保存して同期',
                  icon: const Icon(Icons.save_outlined),
                  onPressed: () => _run(s.sync),
                ),
              ],
              PopupMenuButton<String>(
                tooltip: 'ファイル',
                onSelected: (action) => _run(() async {
                  switch (action) {
                    case 'export':
                      await _export();
                    case 'history':
                      await _history();
                    case 'pause':
                      await _pause();
                    case 'key':
                      await _showKey(_activeCode!);
                    case 'guide':
                      await widget.onGuide!();
                    case 'settings':
                      await widget.onSettings!();
                  }
                }),
                itemBuilder: (_) => [
                  if (s != null) ...[
                    const PopupMenuItem(
                      value: 'export',
                      child: Text('ファイルに保存（別名で書き出す）'),
                    ),
                    const PopupMenuItem(
                      value: 'history',
                      child: Text('変更履歴から別ファイルへ復元'),
                    ),
                    PopupMenuItem(
                      value: 'pause',
                      child: Text(s.paused ? '同期を再開' : '同期を一時停止'),
                    ),
                    if (_activeCode != null && _drive == null)
                      const PopupMenuItem(value: 'key', child: Text('参加キー')),
                  ],
                  if (widget.onGuide != null)
                    const PopupMenuItem(value: 'guide', child: Text('取扱説明')),
                  if (widget.onSettings != null)
                    const PopupMenuItem(value: 'settings', child: Text('設定')),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: SelectableText(_error!),
                ),
              if (_busy) const LinearProgressIndicator(),
              if (s == null)
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.all(24),
                    children: [
                      if (widget.legacyPath != null)
                        Text(
                          '「${p.basename(widget.legacyPath!)}」の全タイトルとタブを共同編集用に取り込みます。',
                        ),
                      FilledButton.icon(
                        onPressed: _busy
                            ? null
                            : () => _run(() => _open(create: true)),
                        icon: const Icon(Icons.group_add),
                        label: Text(
                          widget.legacyPath == null
                              ? '共同メモを作成'
                              : 'このファイルから共同メモを作成',
                        ),
                      ),
                      OutlinedButton(
                        onPressed: _busy ? null : () => _run(() => _open()),
                        child: const Text('他の端末で作成したメモに参加'),
                      ),
                      for (final entry in _rooms)
                        ListTile(
                          leading: const Icon(Icons.groups),
                          title: Text(entry['name'] as String),
                          onTap: _busy
                              ? null
                              : () => _run(() => _open(saved: entry)),
                        ),
                    ],
                  ),
                ),
              if (s != null) ...[
                if (!compact && !_smallKeyboard(context)) _strip(true),
                Expanded(
                  child: _model == null
                      ? const Center(child: Text('タイトルまたはタブを追加してください。'))
                      : NoteEditor(
                          key: _editor,
                          tab: _model!,
                          restoredPosition: _restored,
                          // Keep the body visible when reading a shared note on iOS.
                          focusOnOpen: !Platform.isIOS || _drive == null ||
                              _model!.delta.length == 1 && _model!.delta.first['insert'] == '\n',
                          desktop:
                              Platform.isWindows ||
                              Platform.isMacOS ||
                              Platform.isLinux,
                          fontSize: widget.fontSize,
                          readOnly: s.localFailure,
                          onOperation: (ops) {
                            final id = _model!.id;
                            s.edit((r) => r.applyText(id, ops));
                          },
                          onChanged: (_, _) {},
                        ),
                ),
                if (_title != null && !_smallKeyboard(context)) _strip(false),
                if (_drive != null && !s.localFailure)
                  ValueListenableBuilder<String>(
                    valueListenable: _drive!.status,
                    builder: (_, text, _) => SafeArea(top: false,
                      child: Row(children: [
                        const SizedBox(width: 6), const Icon(Icons.cloud_sync_outlined, size: 18),
                        const SizedBox(width: 6),
                        Expanded(child: Text(text,maxLines: 2,style: const TextStyle(fontSize:12))),
                        if (!s.paused && _drive!.needsConnection)
                          TextButton(onPressed:()=>_run(_reconnect),
                            child:const Text('再接続'))
                        else if (!s.paused) IconButton(tooltip:'MA Driveを開く',visualDensity:VisualDensity.compact,
                          onPressed:()=>_run(DriveDocument.choose),icon:const Icon(Icons.open_in_new,size:18)),
                      ])),
                  )
                else
                ValueListenableBuilder<String>(
                  valueListenable: _status,
                  builder: (_, status, _) => ListTile(
                    dense: true,
                    leading: const Icon(Icons.sync),
                    title: Text(status),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
