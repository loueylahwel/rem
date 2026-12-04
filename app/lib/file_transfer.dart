import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'relay_client.dart';

/// Size of one `fs.download` chunk; the backend caps `length` at 262144.
const int kFsChunkSize = 256 * 1024;

/// Thrown by [downloadToMemory] when the remote file grows past the caller's
/// in-memory cap.
class FileTooLargeException implements Exception {
  FileTooLargeException(this.maxBytes);

  final int maxBytes;

  @override
  String toString() =>
      'File exceeds the ${maxBytes ~/ (1024 * 1024)} MB preview limit';
}

/// Reads a remote file chunk by chunk via `fs.download`, invoking [onChunk]
/// (and awaiting it) with each decoded chunk, the bytes received so far and
/// the reported total size (0 until the backend reports one). The loop ends
/// when the backend flags `eof` or a chunk comes back empty. Returns the
/// reported total size.
///
/// This is the single implementation of the download chunking logic; both
/// the save-to-disk flow and the in-memory previews build on it.
Future<int> fetchFileChunks(
  RelayClient client,
  String path, {
  int chunkSize = kFsChunkSize,
  required FutureOr<void> Function(Uint8List chunk, int received, int total)
      onChunk,
}) async {
  var offset = 0;
  var total = 0;
  while (true) {
    final data = await client.request('fs.download', {
      'path': path,
      'offset': offset,
      'length': chunkSize,
    });
    total = (data['size'] as num?)?.toInt() ?? total;
    final bytes = base64Decode('${data['data'] ?? ''}');
    offset += bytes.length;
    if (bytes.isNotEmpty) await onChunk(bytes, offset, total);
    if (data['eof'] == true || bytes.isEmpty) break;
  }
  return total;
}

/// Reads a whole remote file into memory, throwing [FileTooLargeException]
/// once more than [maxBytes] have been received. [onProgress] receives
/// (received, total) after each chunk. The bytes never touch disk.
Future<Uint8List> downloadToMemory(
  RelayClient client,
  String path, {
  int maxBytes = 16 * 1024 * 1024,
  void Function(int received, int total)? onProgress,
}) async {
  final builder = BytesBuilder(copy: false);
  await fetchFileChunks(client, path, onChunk: (chunk, received, total) {
    if (received > maxBytes) throw FileTooLargeException(maxBytes);
    builder.add(chunk);
    onProgress?.call(received, total);
  });
  return builder.takeBytes();
}

/// Sends a phone file to [target] on the PC with `fs.upload`, one chunk at a
/// time (never the whole file in memory). [onProgress] gets (sent, total).
Future<void> uploadFile(
  RelayClient client,
  File src,
  String target, {
  void Function(int sent, int total)? onProgress,
}) async {
  final total = await src.length();
  final raf = await src.open();
  try {
    var offset = 0;
    do {
      final chunk = await raf.read(kFsChunkSize);
      await client.request('fs.upload', {
        'path': target,
        'data': base64Encode(chunk),
        'offset': offset,
        'append': offset > 0,
      });
      offset += chunk.length;
      onProgress?.call(offset, total);
      if (chunk.isEmpty) break;
    } while (offset < total);
  } finally {
    await raf.close();
  }
}

const _downloadChannel = MethodChannel('pcocket/downloads');

/// Moves a finished download into the phone's public Download/Rem folder
/// via the MediaStore bridge in MainActivity, else the app's documents
/// folder. Returns where it went, for the message.
Future<String> saveToDownloads(File tempFile, String name) async {
  try {
    final ok = await _downloadChannel.invokeMethod<bool>(
      'saveToDownloads',
      {'name': name, 'path': tempFile.path},
    );
    if (ok != true) throw Exception('native save returned $ok');
    return 'Downloads/Rem';
  } catch (_) {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}${Platform.pathSeparator}downloads');
    await dir.create(recursive: true);
    final dest = File('${dir.path}${Platform.pathSeparator}$name');
    if (await dest.exists()) await dest.delete();
    await tempFile.copy(dest.path);
    return dest.path;
  }
}
