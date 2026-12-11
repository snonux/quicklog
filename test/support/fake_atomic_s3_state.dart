import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quicklog/services/preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The channel Android's `AtomicS3State` answers on.
const atomicS3StateChannel = MethodChannel('org.buetow.quicklog/s3-state');

/// Which repair and receipt store the S3 suites run against. Set by the
/// per-backend `setUp` in [forEachS3StateBackend] before any setUp of the
/// suite itself, so preferences built there see the right backend.
bool _atomicBackend = false;

/// A [PreferencesService] for the backend the running test was declared
/// under. The S3 suites build every preferences object through this so the
/// whole suite, not just one adapter test, exercises the Android path: off
/// Android `repairRevision` is always null and a checked clear never refuses.
PreferencesService testPreferences() => PreferencesService(
  atomicStateChannel: atomicS3StateChannel,
  useAtomicS3State: _atomicBackend,
);

/// Declares [body] twice: once over SharedPreferences (Linux and the other
/// desktops) and once over the fake Android atomic store, as two groups.
/// [body] gets the backend so it can declare tests that only one backend
/// can honour, such as the cross-engine stale-clear guard (Android only).
void forEachS3StateBackend(void Function(bool atomic) body) {
  for (final atomic in [false, true]) {
    group(atomic ? '[atomic state]' : '[shared preferences]', () {
      setUp(() {
        _atomicBackend = atomic;
        if (atomic) installFakeAtomicS3State();
      });
      tearDown(() {
        if (atomic) removeFakeAtomicS3State();
        _atomicBackend = false;
      });
      body(atomic);
    });
  }
}

/// Seeds persisted repairs on either backend. Android refuses the bulk
/// [PreferencesService.setDualWritePendingFolders] write, so the atomic run
/// stores the document the native store would read, without revisions.
Future<void> seedRepairs(
  PreferencesService prefs,
  Map<String, ({List<String> uploads, List<String> deletes})> folders,
) async {
  if (!prefs.usesAtomicS3State) {
    await prefs.setDualWritePendingFolders(folders);
    return;
  }
  final shared = await SharedPreferences.getInstance();
  await shared.setString(
    _repairsKey,
    jsonEncode({
      'folders': {
        for (final entry in folders.entries)
          entry.key: {
            'uploads': entry.value.uploads,
            'deletes': entry.value.deletes,
          },
      },
    }),
  );
}

/// Answers the native S3 state channel with a Dart port of
/// `packages/quicklog_platform/.../AtomicS3State.kt`, stored in the mocked
/// SharedPreferences under the same keys the plugin uses. The native code
/// has its own JVM tests; this lets the Dart callers run against it.
void installFakeAtomicS3State() {
  var revision = 0;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(atomicS3StateChannel, (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final prefs = await SharedPreferences.getInstance();
        try {
          switch (call.method) {
            case 'repairRead':
              return jsonEncode(_repairs(prefs, args['legacy'] as String));
            case 'repairMutate':
              return await _mutateRepair(prefs, args, () => '${++revision}');
            case 'clearFailure':
              return await _clearFailure(prefs, args['expected'] as String?);
            case 'receiptConfirm':
              final root = _receipts(prefs);
              (root[args['scope'] as String] ??= {})[args['id'] as String] =
                  args['digest'] as String;
              await prefs.setString(_receiptsKey, jsonEncode(root));
              return null;
            case 'receiptPrune':
              await _pruneReceipts(prefs, args);
              return null;
          }
        } on Object {
          // The plugin maps every failure to one opaque error.
          throw PlatformException(code: 'state');
        }
        throw MissingPluginException();
      });
}

void removeFakeAtomicS3State() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(atomicS3StateChannel, null);
}

const _repairsKey = 'DualWritePending';
const _receiptsKey = 'S3UploadReceipts';
final _noteName = RegExp(r'^ql-[0-9]{6}-[0-9]{6}\.md$');

/// The stored document, else [legacy], normalised to `{folders: {...}}`.
Map<String, dynamic> _repairs(SharedPreferences prefs, String legacy) {
  final root =
      jsonDecode(prefs.getString(_repairsKey) ?? legacy)
          as Map<String, dynamic>;
  final grouped = root['folders'];
  final Map<String, dynamic> folders;
  if (grouped is Map<String, dynamic>) {
    folders = grouped;
  } else if (grouped != null) {
    throw const FormatException('Invalid repair folders.');
  } else if (root.containsKey('directory')) {
    if (!root.containsKey('uploads') && !root.containsKey('deletes')) {
      throw const FormatException('Invalid legacy repair document.');
    }
    folders = {
      root['directory'] as String: {
        'uploads': root['uploads'] as List? ?? [],
        'deletes': root['deletes'] as List? ?? [],
      },
    };
  } else {
    throw const FormatException('Invalid repair document.');
  }
  // Validate like the plugin: every id and revision must be a string.
  for (final queue in folders.values.cast<Map>()) {
    for (final kind in ['uploads', 'deletes']) {
      List<String>.from(queue[kind] as List? ?? const []);
    }
    Map<String, String>.from(queue['revisions'] as Map? ?? const {});
  }
  return {'folders': folders};
}

Future<Map<String, Object>> _mutateRepair(
  SharedPreferences prefs,
  Map<String, dynamic> args,
  String Function() nextRevision,
) async {
  final id = args['id'] as String;
  if (!_noteName.hasMatch(id)) throw ArgumentError.value(id);
  final root = _repairs(prefs, args['legacy'] as String);
  final folders = root['folders'] as Map<String, dynamic>;
  final folder = args['folder'] as String;
  final queue = Map<String, dynamic>.from(folders[folder] as Map? ?? {});
  final revisions = Map<String, dynamic>.from(queue['revisions'] as Map? ?? {});
  final operation = args['operation'] as String;
  if (operation == 'clear' &&
      args['checkRevision'] == true &&
      revisions[id] != args['expectedRevision']) {
    return {'changed': false, 'document': jsonEncode(root)};
  }
  final uploads = [...(queue['uploads'] as List? ?? const [])]..remove(id);
  final deletes = [...(queue['deletes'] as List? ?? const [])]..remove(id);
  switch (operation) {
    case 'upload':
      uploads.add(id);
      revisions[id] = nextRevision();
    case 'delete':
      deletes.add(id);
      revisions[id] = nextRevision();
    case 'clear':
      revisions.remove(id);
    default:
      throw ArgumentError.value(operation);
  }
  if (uploads.isEmpty && deletes.isEmpty) {
    folders.remove(folder);
  } else {
    folders[folder] = {
      'uploads': uploads,
      'deletes': deletes,
      'revisions': revisions,
    };
  }
  final canonical = jsonEncode(root);
  await prefs.setString(_repairsKey, canonical);
  await prefs.remove('DualWritePendingUploads');
  await prefs.remove('DualWritePendingDeletes');
  return {'changed': true, 'document': canonical};
}

Future<bool> _clearFailure(SharedPreferences prefs, String? expected) async {
  if (prefs.getString('StorageMode') != 's3' ||
      prefs.getString('S3DegradedUntil') != expected) {
    return false;
  }
  await prefs.remove('S3DegradedUntil');
  return true;
}

Map<String, Map<String, String>> _receipts(SharedPreferences prefs) {
  final root = jsonDecode(prefs.getString(_receiptsKey) ?? '{}') as Map;
  return {
    for (final entry in root.entries)
      entry.key as String: Map<String, String>.from(entry.value as Map),
  };
}

Future<void> _pruneReceipts(
  SharedPreferences prefs,
  Map<String, dynamic> args,
) async {
  final root = _receipts(prefs);
  final notes = root[args['scope'] as String];
  if (notes == null) return;
  final keep = (args['localIds'] as List).cast<String>().toSet();
  final before = notes.length;
  notes.removeWhere((id, _) => !keep.contains(id));
  if (notes.length == before) return;
  if (notes.isEmpty) root.remove(args['scope']);
  await prefs.setString(_receiptsKey, jsonEncode(root));
}
