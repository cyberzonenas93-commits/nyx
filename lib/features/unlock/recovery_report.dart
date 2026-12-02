import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../../app/theme.dart';
import '../../core/services/auth_service.dart';
import '../../core/services/multi_vault_service.dart';

/// True when any vault on this device has an item index on disk.
/// Used to refuse creating a fresh vault over existing data.
Future<bool> vaultDataExistsOnDisk() async {
  try {
    final docs = await getApplicationDocumentsDirectory();
    await for (final entity in docs.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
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

Future<int> _dirSize(Directory dir) async {
  var total = 0;
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File) {
        try {
          total += await e.length();
        } catch (_) {}
      }
    }
  } catch (_) {}
  return total;
}

String _gb(int bytes) => '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';

/// Builds a plain-text report with no secrets in it: which keychain entries
/// exist, which vaults are known, and which vault folders hold data.
Future<String> buildRecoveryReport(BuildContext context) async {
  final auth = Provider.of<AuthService>(context, listen: false);
  final multi = Provider.of<MultiVaultService>(context, listen: false);
  final out = <String, Object?>{};
  out['app'] = 'recovery-1.0.11';
  out['keychain'] = await auth.recoveryKeychainReport();
  out['vaults'] = multi.vaults
      .map((v) => {
            'id': v.id,
            'name': v.name,
            'primary': v.isPrimary,
          })
      .toList();
  final folders = <Map<String, Object?>>[];
  try {
    final docs = await getApplicationDocumentsDirectory();
    await for (final entity in docs.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name != 'vault' && !name.startsWith('vault')) continue;
      final index = File('${entity.path}/index/items.json');
      final hasIndex = await index.exists();
      String? indexKind;
      if (hasIndex) {
        try {
          final raf = await index.open();
          final first = await raf.read(1);
          await raf.close();
          indexKind = first.isEmpty
              ? 'empty'
              : (first[0] == 0x7B ? 'plain' : 'encrypted');
        } catch (_) {}
      }
      folders.add({
        'folder': name,
        'size': _gb(await _dirSize(entity)),
        'index': hasIndex ? (indexKind ?? 'present') : 'missing',
      });
    }
  } catch (e) {
    out['foldersError'] = e.toString();
  }
  out['folders'] = folders;
  return const JsonEncoder.withIndent('  ').convert(out);
}

/// Shows the report with a Copy button.
Future<void> showRecoveryReport(BuildContext context) async {
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const Center(
      child: CircularProgressIndicator(color: AppTheme.accent),
    ),
  );
  final report = await buildRecoveryReport(context);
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
