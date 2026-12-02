import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../../app/theme.dart';
import '../../core/models/vault_item.dart';
import '../../core/services/vault_cipher.dart';
import '../../core/services/vault_service.dart';

/// Folders under Documents whose readable photos and videos get imported.
/// `Recovered/previews` (small thumbnails) is left out on purpose.
const List<String> _sourceFolders = [
  'Recovered/from-temporary',
  'Recovered/from-vault',
  'picked_images',
  'Inbox',
];

const Map<String, String> _mimeByExt = {
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'heic': 'image/heic',
  'heif': 'image/heif',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'tif': 'image/tiff',
  'tiff': 'image/tiff',
  'mov': 'video/quicktime',
  'mp4': 'video/mp4',
  'm4v': 'video/x-m4v',
  'avi': 'video/x-msvideo',
  'mkv': 'video/x-matroska',
  '3gp': 'video/3gpp',
  'pdf': 'application/pdf',
};

String _ext(String path) {
  final name = path.split('/').last;
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
}

Future<List<File>> _collect() async {
  final docs = await getApplicationDocumentsDirectory();
  final files = <File>[];
  for (final rel in _sourceFolders) {
    final dir = Directory('${docs.path}/$rel');
    if (!await dir.exists()) continue;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File && _mimeByExt.containsKey(_ext(e.path))) files.add(e);
    }
  }
  return files;
}

/// Imports every readable photo and video from the recovery folders into the
/// open vault. Each file is encrypted and the vault index saved to disk
/// (persistImmediately) before its loose copy is deleted, so a failure or
/// interruption never loses a file, and space is not doubled. Safe to run
/// again: it continues with whatever is left.
Future<void> importRecoveredFiles(BuildContext context) async {
  final vault = Provider.of<VaultService>(context, listen: false);
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (vault.indexLoadFailed) {
    messenger?.showSnackBar(const SnackBar(
      content: Text(
          'This vault cannot be saved to (its old key is gone). Close Nyx fully, reopen it, draw your pattern and try again.'),
      backgroundColor: AppTheme.warning,
    ));
    return;
  }
  final files = await _collect();
  if (!context.mounted) return;
  if (files.isEmpty) {
    messenger?.showSnackBar(
        const SnackBar(content: Text('No recovered files left to import')));
    return;
  }

  final progress = ValueNotifier<String>('Preparing ${files.length} files...');
  var cancelled = false;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      backgroundColor: AppTheme.surface,
      title: const Text('Importing recovered files',
          style: TextStyle(color: AppTheme.text)),
      content: ValueListenableBuilder<String>(
        valueListenable: progress,
        builder: (_, text, __) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(color: AppTheme.accent),
            const SizedBox(height: 16),
            Text(text,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppTheme.text)),
            const SizedBox(height: 8),
            Text('Keep Nyx open and the screen on.',
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: AppTheme.text.withOpacity(0.6), fontSize: 12)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => cancelled = true,
          child: const Text('Stop'),
        ),
      ],
    ),
  );

  var done = 0, failed = 0;
  String? lastError;
  for (var i = 0; i < files.length; i++) {
    if (cancelled) break;
    final f = files[i];
    progress.value = 'File ${i + 1} of ${files.length}';
    try {
      if (!await f.exists()) continue;
      if (await VaultCipher.looksEncrypted(f)) continue;
      final ext = _ext(f.path);
      final mime = _mimeByExt[ext];
      final isVideo = mime?.startsWith('video/') ?? false;
      await vault.storeFileFromPath(
        sourceFilePath: f.path,
        filename: f.path.split('/').last,
        mimeType: mime,
        source: VaultItemSource.import,
        queueThumbnailGeneration: !isVideo,
        deduplicate: !isVideo,
        persistImmediately: true,
      );
      await f.delete();
      done++;
    } catch (e) {
      failed++;
      lastError = e.toString();
    }
  }
  try {
    progress.value = 'Making video previews...';
    await vault.backfillMissingVideoThumbnails();
  } catch (_) {}
  if (!context.mounted) return;
  Navigator.of(context).pop();
  progress.dispose();
  final left = files.length - done - failed;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: AppTheme.surface,
      title: const Text('Import finished',
          style: TextStyle(color: AppTheme.text)),
      content: SelectableText(
        'Imported $done of ${files.length} files.'
        '${failed > 0 ? '\n$failed failed and were kept in Files: ${lastError ?? ''}' : ''}'
        '${left > 0 ? '\n$left not done yet; tap Import recovered files again.' : ''}',
        style: const TextStyle(color: AppTheme.text),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}
