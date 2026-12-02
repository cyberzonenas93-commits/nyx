import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/theme.dart';
import '../../core/services/auth_service.dart';
import '../../core/services/encryption_service.dart';
import '../../core/services/multi_vault_service.dart';
import '../../core/services/vault_cipher.dart';

const String kRecoveryBuild = 'recovery-1.0.12';

/// True when any vault on this device has an item index on disk.
/// Used to refuse creating a fresh vault over existing data.
Future<bool> vaultDataExistsOnDisk() async {
  try {
    final docs = await getApplicationDocumentsDirectory();
    await for (final entity in docs.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = _base(entity.path);
      if (name != 'vault' && !name.startsWith('vault_')) continue;
      if (await File('${entity.path}/index/items.json').exists()) return true;
    }
  } catch (e) {
    debugPrint('[Recovery] vaultDataExistsOnDisk failed: $e');
    // Unknown: be safe and say data exists, so nothing gets set up over it.
    return true;
  }
  return false;
}

String _base(String p) => p.split(Platform.pathSeparator).last;

String _gb(int bytes) =>
    '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';

Future<Map<String, Object?>> _dirStats(Directory dir) async {
  var total = 0;
  var files = 0;
  final exts = <String, int>{};
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      files++;
      try {
        total += await e.length();
      } catch (_) {}
      final name = _base(e.path);
      final dot = name.lastIndexOf('.');
      final ext = dot > 0 ? name.substring(dot + 1).toLowerCase() : '(none)';
      exts[ext] = (exts[ext] ?? 0) + 1;
    }
  } catch (e) {
    return {'error': e.toString()};
  }
  final top = exts.entries.toList()..sort((a, b) => b.value - a.value);
  return {
    'size': _gb(total),
    'files': files,
    'types': {for (final e in top.take(6)) e.key: e.value},
  };
}

/// Up to [max] encrypted payload files in a vault folder (not index or
/// thumbnails), plus counts and the newest change time.
Future<Map<String, Object?>> _payloadScan(Directory dir, int max) async {
  final sample = <File>[];
  var encrypted = 0;
  var plain = 0;
  DateTime? newest;
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final rel = e.path.substring(dir.path.length);
      if (rel.contains('/index/') || rel.contains('/thumbnails/')) continue;
      try {
        final st = await e.stat();
        if (newest == null || st.modified.isAfter(newest)) newest = st.modified;
        if (await VaultCipher.looksEncrypted(e)) {
          encrypted++;
          if (sample.length < max) sample.add(e);
        } else {
          plain++;
        }
      } catch (_) {}
    }
  } catch (_) {}
  return {
    'encrypted': encrypted,
    'notEncrypted': plain,
    'newest': newest?.toIso8601String(),
    '_sample': sample,
  };
}

/// First chunk of an encrypted file, enough to test a key without reading
/// a whole video into memory.
Future<Uint8List> _firstChunk(File f) async {
  const want = 1 +
      VaultCipher.nonceLength +
      VaultCipher.chunkPlaintextSize +
      VaultCipher.tagLength;
  final raf = await f.open();
  try {
    return await raf.read(want);
  } finally {
    await raf.close();
  }
}

String _fileIdOf(File f) {
  final name = _base(f.path);
  final dot = name.indexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

String _shortErr(Object e) {
  final s = e.toString();
  return s.length > 80 ? s.substring(0, 80) : s;
}

/// Tries every stored credential's master key on each vault folder's index
/// and on a few payload files. Read-only: nothing is opened or changed.
Future<Map<String, Object?>> _keyProbe(
    AuthService auth, List<Directory> vaultDirs) async {
  final keys = await auth.recoveryCandidateKeys();
  final cipher = VaultCipher(EncryptionService());
  final out = <String, Object?>{'keysFound': keys.keys.toList()..sort()};
  for (final dir in vaultDirs) {
    final folder = _base(dir.path);
    final res = <String, Object?>{};
    final indexFile = File('${dir.path}/index/items.json');
    Uint8List? indexBytes;
    if (await indexFile.exists()) {
      try {
        indexBytes = await indexFile.readAsBytes();
      } catch (_) {}
    }
    final scan = await _payloadScan(dir, 3);
    final sample = (scan.remove('_sample') as List<File>?) ?? const [];
    final chunks = <File, Uint8List>{};
    for (final f in sample) {
      try {
        chunks[f] = await _firstChunk(f);
      } catch (_) {}
    }
    for (final entry in keys.entries) {
      final r = <String, Object?>{};
      if (indexBytes != null) {
        try {
          final plain = cipher.decryptBytes(
              masterKey: entry.value, fileId: 'index:items', onDisk: indexBytes);
          final json = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
          r['index'] = 'OPENS (${(json['items'] as List?)?.length ?? 0} items)';
        } catch (e) {
          r['index'] = 'no: ${_shortErr(e)}';
        }
      }
      var ok = 0;
      String? lastErr;
      for (final c in chunks.entries) {
        try {
          cipher.decryptBytes(
              masterKey: entry.value, fileId: _fileIdOf(c.key), onDisk: c.value);
          ok++;
        } catch (e) {
          lastErr = _shortErr(e);
        }
      }
      if (chunks.isNotEmpty) {
        r['files'] = '$ok of ${chunks.length} open'
            '${ok < chunks.length && lastErr != null ? ' ($lastErr)' : ''}';
      }
      if (r.isNotEmpty) res[entry.key] = r;
    }
    out[folder] = {'payloads': scan, 'keys': res};
  }
  return out;
}

Future<List<Directory>> _vaultDirs() async {
  final docs = await getApplicationDocumentsDirectory();
  final dirs = <Directory>[];
  await for (final e in docs.list(followLinks: false)) {
    if (e is Directory && _base(e.path).startsWith('vault')) dirs.add(e);
  }
  return dirs;
}

/// Builds a plain-text report with no secrets in it.
Future<String> buildRecoveryReport(BuildContext context) async {
  final auth = Provider.of<AuthService>(context, listen: false);
  final multi = Provider.of<MultiVaultService>(context, listen: false);
  final out = <String, Object?>{'app': kRecoveryBuild};
  out['keychain'] = await auth.recoveryKeychainReport();
  out['vaults'] = multi.vaults
      .map((v) => {
            'id': v.id.substring(0, 8),
            'name': v.name,
            'primary': v.isPrimary,
            'created': v.createdAt.toIso8601String(),
            'trigger': v.triggerCode == 'pattern'
                ? 'pattern'
                : (RegExp(r'^\d+$').hasMatch(v.triggerCode)
                    ? 'numeric'
                    : 'other'),
          })
      .toList();

  // Where the app's space goes: every top-level container folder.
  final space = <String, Object?>{};
  try {
    final docs = await getApplicationDocumentsDirectory();
    final root = docs.parent;
    await for (final e in root.list(followLinks: false)) {
      if (e is Directory) space[_base(e.path)] = await _dirStats(e);
    }
    await for (final e in docs.list(followLinks: false)) {
      if (e is Directory) space['Documents/${_base(e.path)}'] = await _dirStats(e);
    }
    final tmp = await getTemporaryDirectory();
    space['tmp(${_base(tmp.path)})'] = await _dirStats(tmp);
  } catch (e) {
    space['error'] = e.toString();
  }
  try {
    final icloud = await const MethodChannel('com.angelonartey.nyx/icloud')
        .invokeMethod<String>('getICloudContainerPath');
    space['iCloudContainer'] = icloud == null
        ? 'none'
        : await _dirStats(Directory(icloud));
  } catch (e) {
    space['iCloudContainer'] = 'error: ${_shortErr(e)}';
  }
  out['space'] = space;

  // Index files of every vault folder.
  final dirs = await _vaultDirs();
  final indexes = <String, Object?>{};
  for (final d in dirs) {
    final idx = Directory('${d.path}/index');
    if (!await idx.exists()) continue;
    final files = <String, Object?>{};
    await for (final f in idx.list(followLinks: false)) {
      if (f is! File) continue;
      try {
        final st = await f.stat();
        final raf = await f.open();
        final first = await raf.read(1);
        await raf.close();
        files[_base(f.path)] =
            '${st.size} B, ${st.modified.toIso8601String()}, '
            'first byte ${first.isEmpty ? '-' : first[0]}';
      } catch (_) {}
    }
    indexes[_base(d.path)] = files;
  }
  out['indexes'] = indexes;
  out['keyTest'] = await _keyProbe(auth, dirs);
  return const JsonEncoder.withIndent('  ').convert(out);
}

/// Copies every unencrypted picture Nyx holds (thumbnails and posters of
/// all vaults, plus any decrypted copies left in tmp) into one zip and
/// opens the share sheet so it can be saved to Files. Copy-only.
Future<void> _exportPreviews(BuildContext context) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    final tmp = await getTemporaryDirectory();
    final outDir = Directory('${tmp.path}/nyx_recovery_export');
    if (await outDir.exists()) await outDir.delete(recursive: true);
    await outDir.create(recursive: true);
    final zipPath = '${outDir.path}/nyx-previews.zip';
    final encoder = ZipFileEncoder();
    encoder.create(zipPath, level: ZipFileEncoder.store);
    var added = 0;
    for (final d in await _vaultDirs()) {
      final thumbs = Directory('${d.path}/thumbnails');
      if (!await thumbs.exists()) continue;
      await for (final f in thumbs.list(recursive: true, followLinks: false)) {
        if (f is! File) continue;
        if (await VaultCipher.looksEncrypted(f)) continue;
        await encoder.addFile(
            f, '${_base(d.path)}/thumbnails/${f.path.substring(thumbs.path.length + 1)}');
        added++;
      }
    }
    // Decrypted copies a killed session left behind are full originals.
    await for (final f in tmp.list(recursive: true, followLinks: false)) {
      if (f is! File || f.path.startsWith(outDir.path)) continue;
      if (await VaultCipher.looksEncrypted(f)) continue;
      await encoder.addFile(f, 'tmp/${f.path.substring(tmp.path.length + 1)}');
      added++;
    }
    await encoder.close();
    if (added == 0) {
      messenger?.showSnackBar(
          const SnackBar(content: Text('No unencrypted previews found')));
      return;
    }
    await Share.shareXFiles([XFile(zipPath)],
        subject: 'Nyx previews ($added files)');
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('Export failed: $e')));
  }
}

/// Shows the report with Copy and Save previews buttons.
Future<void> showRecoveryReport(BuildContext context) async {
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const Center(
      child: CircularProgressIndicator(color: AppTheme.accent),
    ),
  );
  String report;
  try {
    report = await buildRecoveryReport(context);
  } catch (e) {
    report = 'Report failed: $e';
  }
  if (!context.mounted) return;
  Navigator.of(context).pop();
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: AppTheme.surface,
      title: const Text('Recovery info',
          style: TextStyle(color: AppTheme.text)),
      content: SingleChildScrollView(
        child: SelectableText(
          report,
          style: const TextStyle(
              color: AppTheme.text, fontSize: 12, fontFamily: 'Courier'),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => _exportPreviews(ctx),
          child: const Text('Save previews'),
        ),
        TextButton(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: report));
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
              const SnackBar(content: Text('Copied')),
            );
          },
          child: const Text('Copy'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}
