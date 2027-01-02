import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/document.dart';
import 'automatic_collaboration.dart';
import 'document_store.dart';
import 'drive_document.dart';

/// Reuse the same immutable SQLite bytes and room on retries and upgrades.
class DriveShare {
  static String filename(String input) {
    final name = input.trim().replaceFirst(
      RegExp(r'\.tnote$', caseSensitive: false),
      '',
    );
    if (name.isEmpty ||
        name.startsWith('.') ||
        name.endsWith('.') ||
        name.endsWith(' ') ||
        utf8.encode(name).length > 180 ||
        RegExp(r'[<>:"/\\|?*\x00-\x1f]').hasMatch(name) ||
        RegExp(
          r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
          caseSensitive: false,
        ).hasMatch(name)) {
      throw const FormatException('別のファイル名を入力してください。');
    }
    return '$name.tnote';
  }

  static Future<String> stage({
    required List<NoteDocument> documents,
    required String active,
    required String name,
    required Directory support,
    Directory? root,
  }) async {
    final filename = DriveShare.filename(name);
    final notes = documents
        .map((d) => NoteDocument.fromJson(d.toJson()))
        .toList();
    if (notes.isEmpty ||
        !notes.any((d) => d.id == active) ||
        notes.any((d) => d.isPlainText)) {
      throw const FormatException('共有するメモを選んでください。');
    }
    final id = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              filename,
              for (final d in notes)
                [
                  d.id,
                  d.name,
                  for (final tab in d.tabs)
                    [tab.id, tab.name, tab.text, tab.delta],
                ],
            ]),
          ),
        )
        .toString();
    final base =
        root?.path ??
        await DriveDocument.channel.invokeMethod<String>('driveRoot');
    if (base == null) throw const FormatException('MA Driveの共有領域が利用できません。');
    final folder = Directory(p.join(base, 'New', id));
    await folder.create(recursive: true);
    final file = File(p.join(folder.path, filename));
    final marker = File(p.join(folder.path, 'ready.json'));
    if (!await marker.exists()) {
      if (!await file.exists()) {
        await DocumentStore().saveWorkspace(
          notes,
          active,
          file.path,
          create: true,
        );
      }
      final room = await AutomaticCollaboration.prepare(
        source: file,
        support: support,
        stableScope: id,
      );
      final temp = File('${marker.path}.part');
      await temp.writeAsString(
        jsonEncode({'name': filename, 'room': room.room}),
        flush: true,
      );
      await temp.rename(marker.path);
    }
    return id;
  }
}
