import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'file_transfer.dart';
import 'pages/files_page.dart';
import 'relay_client.dart';
import 'util.dart';

/// A file shared to Rem from another app, copied into the app's cache by
/// ShareActivity (Android).
class SharedFile {
  SharedFile(this.path, this.name, this.size);

  final String path;
  final String name;
  final int size;
}

/// What the Share sheet gave Rem: files, or text alone (a link).
class SharedPayload {
  SharedPayload(this.files, this.text);

  final List<SharedFile> files;
  final String? text;
}

/// "Send to PC" from Android's Share sheet: the shared items wait here
/// until the dashboard has a connected PC to send them to.
class ShareInbox {
  ShareInbox._();

  static final ShareInbox instance = ShareInbox._();

  static const _channel = MethodChannel('rem/share');

  final StreamController<SharedPayload> _ctrl =
      StreamController<SharedPayload>.broadcast();
  bool _started = false;

  /// The newest share not handled yet.
  SharedPayload? pending;

  /// Emits each new share.
  Stream<SharedPayload> get stream => _ctrl.stream;

  void start() {
    if (_started) return;
    _started = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'ready') await _take();
    });
    unawaited(_take()); // shared while the app was closed
  }

  Future<void> _take() async {
    Object? raw;
    try {
      raw = await _channel.invokeMethod<Object?>('take');
    } catch (_) {
      return; // not Android, or no share bridge
    }
    if (raw is! Map) return;
    final files = <SharedFile>[];
    for (final f in (raw['files'] as List? ?? const [])) {
      if (f is! Map) continue;
      final path = '${f['path'] ?? ''}';
      if (path.isEmpty) continue;
      files.add(SharedFile(path, '${f['name'] ?? 'file'}',
          (f['size'] as num?)?.toInt() ?? 0));
    }
    final text = raw['text'] as String?;
    if (files.isEmpty && (text == null || text.trim().isEmpty)) return;
    final payload = SharedPayload(files, text);
    pending = payload;
    _ctrl.add(payload);
  }
}

String _pcJoin(String dir, String name) {
  if (dir.endsWith('/') || dir.endsWith('\\')) return '$dir$name';
  return dir.startsWith('/') ? '$dir/$name' : '$dir\\$name';
}

/// [name], or "name (2).ext" when the PC folder already has it: an upload
/// never overwrites a file on the PC.
String _freeName(String name, Set<String> taken) {
  if (!taken.contains(name.toLowerCase())) return name;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 2;; i++) {
    final candidate = '$stem ($i)$ext';
    if (!taken.contains(candidate.toLowerCase())) return candidate;
  }
}

/// Sends what was shared to the PC: text to its clipboard; files into a
/// folder the user picks on the PC (the last one is offered first).
Future<void> sendSharedToPc(
  BuildContext context,
  RelayClient client,
  SharedPayload payload, {
  required String pcKey,
}) async {
  if (payload.files.isEmpty) {
    try {
      await client.request('clipboard.set', {'text': payload.text ?? ''});
      if (context.mounted) showMessage(context, "Sent to the PC's clipboard");
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
    return;
  }
  final files = payload.files;
  final prefsKey = 'send_to_pc_folder:$pcKey';
  final prefs = await SharedPreferences.getInstance();
  if (!context.mounted) return;
  final dest = await Navigator.of(context).push<String>(MaterialPageRoute(
    builder: (_) => FilesPage(
      client: client,
      pickFolderFor:
          files.length == 1 ? 'Save here' : 'Save ${files.length} files here',
      initialPath: prefs.getString(prefsKey),
    ),
  ));
  if (dest == null || dest.isEmpty) {
    if (context.mounted) showMessage(context, 'Not sent');
    return;
  }
  await prefs.setString(prefsKey, dest);
  if (!context.mounted) return;

  final total = files.fold<int>(0, (a, f) => a + f.size);
  final status = ValueNotifier<(String, double)>((files.first.name, 0));
  unawaited(showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => ValueListenableBuilder<(String, double)>(
      valueListenable: status,
      builder: (ctx, s, _) => AlertDialog(
        title: const Text('Sending to the PC'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(s.$1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            LinearProgressIndicator(value: s.$2 <= 0 ? null : s.$2),
            const SizedBox(height: 8),
            Text('${(s.$2 * 100).toStringAsFixed(0)}%'),
          ],
        ),
      ),
    ),
  ));
  Object? failure;
  var sent = 0;
  var lastName = files.first.name;
  try {
    final taken = <String>{};
    try {
      final data = await client.request('fs.list', {'path': dest});
      for (final e in (data['entries'] as List? ?? const [])) {
        if (e is Map) taken.add('${e['name']}'.toLowerCase());
      }
    } catch (_) {
      // Can't list it: the upload says why if it can't write either.
    }
    var done = 0;
    for (final f in files) {
      final name = _freeName(f.name, taken);
      lastName = name;
      taken.add(name.toLowerCase());
      status.value = (name, total == 0 ? 0 : done / total);
      await uploadFile(client, File(f.path), _pcJoin(dest, name),
          onProgress: (s, _) {
        status.value = (name, total == 0 ? 0 : ((done + s) / total).clamp(0, 1));
      });
      done += f.size;
      sent++;
    }
  } catch (e) {
    failure = e;
  } finally {
    for (final f in files) {
      try {
        await File(f.path).delete();
      } catch (_) {}
    }
  }
  if (!context.mounted) return;
  Navigator.of(context).pop(); // the progress dialog
  if (failure != null) {
    showError(context,
        sent == 0 ? '$failure' : 'Sent $sent of ${files.length}: $failure');
  } else {
    showMessage(
        context,
        files.length == 1
            ? 'Sent $lastName to $dest'
            : 'Sent ${files.length} files to $dest');
  }
}

Future<void> _receiving = Future.value();

/// The PC's "Send to phone" (files.incoming): downloads each file into
/// Downloads/Rem, one batch after another.
void receiveFromPc(
  BuildContext context,
  RelayClient client,
  Map<String, dynamic> data,
) {
  final files = <(String, String, int)>[];
  for (final f in (data['files'] as List? ?? const [])) {
    if (f is! Map) continue;
    final path = '${f['path'] ?? ''}';
    var name = '${f['name'] ?? ''}'.split(RegExp(r'[\\/]')).last.trim();
    if (path.isEmpty) continue;
    if (name.isEmpty || name == '.' || name == '..') name = 'file';
    files.add((path, name, (f['size'] as num?)?.toInt() ?? 0));
  }
  if (files.isEmpty) return;
  _receiving = _receiving.then((_) async {
    if (context.mounted) await _receive(context, client, files);
  });
}

Future<void> _receive(
  BuildContext context,
  RelayClient client,
  List<(String, String, int)> files,
) async {
  final what = files.length == 1 ? files.first.$2 : '${files.length} files';
  if (context.mounted) showMessage(context, 'Getting $what from the PC…');
  final dir = Directory(
      '${(await getTemporaryDirectory()).path}${Platform.pathSeparator}incoming');
  await dir.create(recursive: true);
  var saved = 0;
  String? where;
  Object? failure;
  for (final (path, name, _) in files) {
    final temp = File('${dir.path}${Platform.pathSeparator}$name');
    try {
      if (await temp.exists()) await temp.delete();
      await fetchFileChunks(client, path, onChunk: (chunk, _, _) async {
        await temp.writeAsBytes(chunk, mode: FileMode.append, flush: true);
      });
      if (!await temp.exists()) await temp.create(); // an empty file
      where = await saveToDownloads(temp, name);
      saved++;
    } catch (e) {
      failure = e;
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }
  if (!context.mounted) return;
  if (failure != null && saved == 0) {
    showError(context, "Couldn't get $what from the PC: $failure");
  } else if (failure != null) {
    showError(context, 'Got $saved of ${files.length} files: $failure');
  } else {
    showMessage(context, '$what saved to $where');
  }
}
