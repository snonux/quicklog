import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quicklog/services/active_note_store.dart';
import 'package:quicklog/services/preferences.dart';
import 'package:quicklog/services/s3_object_client.dart';
import 'package:quicklog/services/s3_operation_lease.dart';
import 'package:quicklog/services/s3_session_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/memory_s3_object_client.dart';

/// Pins the [ActiveNoteStore.createNote] outcome matrix per storage mode on
/// the paths that s3_active_store_test.dart and invalid_s3_endpoint_test.dart
/// do not cover: when S3 is skipped, and which error wins when the local
/// write fails as well as S3.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime(2026, 9, 27, 11, 30);
  const id = 'ql-260927-113000.md';

  late Directory tmp;
  late S3SessionController session;
  late MemoryS3ObjectClient fakeS3;
  late int factoryCalls;
  // While true, a leaseBusy store's lease reports the S3 lane as held.
  late bool laneHeld;
  // What the S3 client factory throws instead of returning [fakeS3].
  Object? factoryError;

  /// A store over prefs seeded with [mode]; [credentials] false leaves the
  /// S3 keys empty, [blockLocal] points the log directory below a regular
  /// file so every local write fails. [leaseBusy] makes every S3 operation
  /// lease report that another engine holds the S3 write lane.
  Future<ActiveNoteStore> storeFor(
    StorageMode mode, {
    bool credentials = true,
    bool blockLocal = false,
    bool leaseBusy = false,
  }) async {
    var dir = tmp.path;
    if (blockLocal) {
      await File(p.join(tmp.path, 'blocked')).writeAsString('not a dir');
      dir = p.join(tmp.path, 'blocked', 'sub');
    }
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.Directory': dir,
      'flutter.StorageMode': mode.name,
      if (credentials) 'flutter.S3AccessKeyId': 'AKIA_TEST',
      if (credentials) 'flutter.S3SecretAccessKey': 'secret_test',
    });
    final prefs = PreferencesService();
    session = S3SessionController(preferences: prefs);
    await session.load();
    return ActiveNoteStore(
      preferences: prefs,
      session: session,
      s3ClientFactory: (_) {
        factoryCalls++;
        final error = factoryError;
        if (error != null) throw error;
        return fakeS3;
      },
      operationLeaseFactory: leaseBusy
          ? () => _BusyLease(() => laneHeld)
          : null,
    );
  }

  String? remoteText() {
    final bytes = fakeS3.objects[id];
    return bytes == null ? null : utf8.decode(bytes);
  }

  String? localText() {
    final file = File(p.join(tmp.path, id));
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql-create-outcomes-');
    fakeS3 = MemoryS3ObjectClient();
    factoryCalls = 0;
    factoryError = null;
    laneHeld = true;
  });

  tearDown(() async {
    session.dispose();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('local mode', () {
    test('never builds an S3 client, even with broken settings', () async {
      final active = await storeFor(StorageMode.local);
      factoryError = const S3ConfigException('bad endpoint');

      final result = await active.createNote('local', now: now);

      expect(result.outcome, NoteCreateOutcome.saved);
      expect(result.entry.id, id);
      expect(localText(), 'local');
      expect(factoryCalls, 0);
      expect(session.isDegraded, isFalse);
    });

    test('quick successive notes get distinct ids, none overwritten', () async {
      final active = await storeFor(StorageMode.local);

      final ids = <String>[];
      for (final text in ['one', 'two', 'three']) {
        ids.add((await active.createNote(text)).entry.id);
      }

      expect(ids.toSet(), hasLength(3));
      final texts = [
        for (final id in ids) File(p.join(tmp.path, id)).readAsStringSync(),
      ];
      expect(texts, ['one', 'two', 'three']);
    });

    test('without credentials is not a fallback and arms nothing', () async {
      final active = await storeFor(StorageMode.local, credentials: false);

      final result = await active.createNote('local', now: now);

      expect(result.outcome, NoteCreateOutcome.saved);
      expect(session.isDegraded, isFalse);
    });

    test('a local failure propagates', () async {
      final active = await storeFor(StorageMode.local, blockLocal: true);

      await expectLater(
        active.createNote('lost', now: now),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  for (final mode in [StorageMode.s3, StorageMode.both]) {
    group('${mode.name} mode', () {
      test('inside the degrade window: local only, S3 untouched', () async {
        final active = await storeFor(mode);
        await session.markS3Failed();

        final result = await active.createNote('degraded', now: now);

        expect(result.outcome, NoteCreateOutcome.savedLocalOnly);
        expect(result.entry.id, id);
        expect(localText(), 'degraded');
        expect(factoryCalls, 0);
        expect(fakeS3.calls, 0);
      });

      test('without credentials: local only and arms the window', () async {
        final active = await storeFor(mode, credentials: false);

        final result = await active.createNote('no creds', now: now);

        expect(result.outcome, NoteCreateOutcome.savedLocalOnly);
        expect(localText(), 'no creds');
        expect(factoryCalls, 0);
        expect(session.isDegraded, isTrue);
      });

      test('invalid settings: kept locally once, no window armed', () async {
        final active = await storeFor(mode);
        factoryError = const S3ConfigException('bad endpoint');

        final result = await active.createNote('settings', now: now);

        expect(result.outcome, NoteCreateOutcome.savedLocalS3SettingsInvalid);
        expect(result.entry.id, id);
        expect(localText(), 'settings');
        expect(
          tmp.listSync().where((e) => e.path.endsWith('.md')),
          hasLength(1),
        );
        expect(session.isDegraded, isFalse);
      });

      test('invalid settings with a failing local write: the local error '
          'propagates', () async {
        final active = await storeFor(mode, blockLocal: true);
        factoryError = const S3ConfigException('bad endpoint');

        await expectLater(
          active.createNote('lost', now: now),
          throwsA(isA<FileSystemException>()),
        );
        expect(session.isDegraded, isFalse);
      });

      test('S3 outage with a failing local write: the local error '
          'propagates', () async {
        final active = await storeFor(mode, blockLocal: true);
        fakeS3.alwaysFail = Exception('network down');

        await expectLater(
          active.createNote('lost', now: now),
          throwsA(isA<FileSystemException>()),
        );
        expect(fakeS3.objects, isEmpty);
        expect(session.isDegraded, isTrue);
      });

      if (mode == StorageMode.both) {
        test('ArgumentError with a failing local write: the ArgumentError '
            'propagates', () async {
          final active = await storeFor(mode, blockLocal: true);
          fakeS3.alwaysFail = ArgumentError('bad key');

          await expectLater(
            active.createNote('lost', now: now),
            throwsA(isA<ArgumentError>()),
          );
          expect(session.isDegraded, isFalse);
        });

        test('S3 outage with a failing local write: the local error keeps '
            'its original stack trace', () async {
          final active = await storeFor(mode, blockLocal: true);
          fakeS3.alwaysFail = Exception('network down');

          StackTrace? stack;
          try {
            await active.createNote('lost', now: now);
          } on FileSystemException catch (_, st) {
            stack = st;
          }
          // The trace points at the failed local write, not at the rethrow
          // inside the S3 fallback.
          expect(stack.toString(), contains('log_service.dart'));
        });

        test('S3 lane busy with a failing local write: the local error '
            'propagates, not S3OperationBusy', () async {
          final active = await storeFor(
            mode,
            blockLocal: true,
            leaseBusy: true,
          );

          await expectLater(
            active.createNote('lost', now: now),
            throwsA(isA<FileSystemException>()),
          );
          expect(fakeS3.objects, isEmpty);
        });

        test('S3 lane busy with a working local write: kept locally, '
            'nothing thrown', () async {
          final active = await storeFor(mode, leaseBusy: true);

          final result = await active.createNote('busy', now: now);

          expect(result.outcome, NoteCreateOutcome.savedLocalQueued);
          expect(localText(), 'busy');
          expect(fakeS3.objects, isEmpty);
        });
      } else {
        test(
          'ArgumentError propagates before any local write is attempted',
          () async {
            final active = await storeFor(mode);
            fakeS3.alwaysFail = ArgumentError('bad key');

            await expectLater(
              active.createNote('lost', now: now),
              throwsA(isA<ArgumentError>()),
            );
            expect(localText(), isNull);
            expect(tmp.listSync(), isEmpty);
            expect(session.isDegraded, isFalse);
          },
        );
      }

      test('without an explicit time, the S3 key and the local fallback '
          'share one id', () async {
        final active = await storeFor(mode);
        // The put lands, then the response is lost: the note falls back to
        // local, and both copies must carry the same stamp.
        fakeS3.putSucceedsButThrows = Exception('response lost');

        final result = await active.createNote('same id');

        expect(result.outcome, NoteCreateOutcome.savedLocalOnly);
        expect(fakeS3.objects.keys, [result.entry.id]);
        expect(
          File(p.join(tmp.path, result.entry.id)).readAsStringSync(),
          'same id',
        );
        expect(
          tmp.listSync().where((e) => e.path.endsWith('.md')),
          hasLength(1),
        );
      });
    });
  }

  test(
    's3 mode: the S3 entry is returned and no local copy is written',
    () async {
      final active = await storeFor(StorageMode.s3);

      final result = await active.createNote('bucket', now: now);

      expect(result.outcome, NoteCreateOutcome.saved);
      expect(result.entry.id, id);
      expect(fakeS3.objects.keys, [id]);
      expect(localText(), isNull);
    },
  );

  test('both mode: a failing local write with S3 up is savedS3Only and '
      'arms no window', () async {
    final active = await storeFor(StorageMode.both, blockLocal: true);

    final result = await active.createNote('bucket only', now: now);

    expect(result.outcome, NoteCreateOutcome.savedS3Only);
    expect(result.entry.id, id);
    expect(fakeS3.objects.keys, [id]);
    expect(session.isDegraded, isFalse);
  });

  // Local + S3 promises every note lands in the bucket too. A create that
  // kept only its local copy must queue the upload on every path, so the
  // recovery replay (retryS3 -> onRecovered) catches it up unprompted.
  group('both mode: a create that missed S3 is queued for upload', () {
    test('S3 outage: the next successful retry uploads it', () async {
      final active = await storeFor(StorageMode.both);
      fakeS3.alwaysFail = Exception('network down');

      final result = await active.createNote('outage', now: now);
      expect(result.outcome, NoteCreateOutcome.savedLocalOnly);
      expect(fakeS3.objects, isEmpty);

      fakeS3.alwaysFail = null;
      expect(await session.retryS3(), S3RetryResult.reachable);

      expect(remoteText(), 'outage');
    });

    test('inside the degrade window: the next successful retry uploads '
        'it', () async {
      final active = await storeFor(StorageMode.both);
      await session.markS3Failed();

      final result = await active.createNote('degraded', now: now);
      expect(result.outcome, NoteCreateOutcome.savedLocalOnly);
      expect(fakeS3.calls, 0);

      expect(await session.retryS3(), S3RetryResult.reachable);

      expect(remoteText(), 'degraded');
    });

    test('without credentials: uploaded once credentials are saved and '
        'S3 is retried', () async {
      final active = await storeFor(StorageMode.both, credentials: false);

      final result = await active.createNote('no creds', now: now);
      expect(result.outcome, NoteCreateOutcome.savedLocalOnly);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('S3AccessKeyId', 'AKIA_TEST');
      await prefs.setString('S3SecretAccessKey', 'secret_test');
      expect(await session.retryS3(), S3RetryResult.reachable);

      expect(remoteText(), 'no creds');
    });

    test('S3 lane busy: the replay uploads it', () async {
      final active = await storeFor(StorageMode.both, leaseBusy: true);

      final result = await active.createNote('busy', now: now);
      expect(result.outcome, NoteCreateOutcome.savedLocalQueued);
      expect(fakeS3.objects, isEmpty);

      // Once the other engine lets go, the replay finds the queued upload.
      laneHeld = false;
      await active.replayDualWriteRepairs();

      expect(remoteText(), 'busy');
    });

    test('a create that reached S3 queues nothing', () async {
      final active = await storeFor(StorageMode.both);

      await active.createNote('both', now: now);
      fakeS3.objects.remove(id);
      await active.replayDualWriteRepairs();

      expect(fakeS3.objects, isEmpty);
    });

    test('a failing local write queues nothing', () async {
      final active = await storeFor(StorageMode.both, blockLocal: true);
      fakeS3.alwaysFail = Exception('network down');

      await expectLater(
        active.createNote('lost', now: now),
        throwsA(isA<FileSystemException>()),
      );
      fakeS3.alwaysFail = null;
      await session.retryS3();

      expect(fakeS3.objects, isEmpty);
    });
  });

  // Save and import now refuse an S3 mode without keys, so these are values
  // stored by an older version. Every entry point reacts the same way: arm
  // the degrade window once, never push an armed one forward, touch no S3.
  group('stored S3 mode without credentials', () {
    Future<void> dropCredentials() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('S3AccessKeyId');
      await prefs.remove('S3SecretAccessKey');
    }

    for (final mode in [StorageMode.s3, StorageMode.both]) {
      test('${mode.name}: an armed window is not pushed forward', () async {
        final active = await storeFor(mode, credentials: false);
        await session.markS3Failed();
        final until = session.degradedUntil;

        await active.resolve();
        await active.resolveBrowserSources();
        await active.createNote('kept', now: now);
        await active.replayS3OnlyLocalNotes(retryWhileDegraded: true);

        expect(session.degradedUntil, until);
        expect(localText(), 'kept');
        expect(factoryCalls, 0);
      });
    }

    test('s3: recovery replay arms the window and keeps the note', () async {
      final active = await storeFor(StorageMode.s3, credentials: false);
      File(p.join(tmp.path, id)).writeAsStringSync('waiting');

      await active.replayS3OnlyLocalNotes();

      expect(session.isDegraded, isTrue);
      expect(localText(), 'waiting');
      expect(factoryCalls, 0);
    });

    test('both: repair replay arms the window and keeps the queue', () async {
      final active = await storeFor(StorageMode.both);
      await session.markS3Failed();
      await active.createNote('queued', now: now);
      await dropCredentials();
      // Switching through local clears the window without a recovery run.
      await session.setPreferredMode(StorageMode.local);
      await session.setPreferredMode(StorageMode.both);
      expect(session.isDegraded, isFalse);

      await active.replayDualWriteRepairs();

      expect(session.isDegraded, isTrue);
      expect(fakeS3.objects, isEmpty);
      expect(factoryCalls, 0);
    });
  });
}

/// A lease another Flutter engine holds while [held] returns true: [acquire]
/// fails then, so every S3 operation throws [S3OperationBusy].
class _BusyLease extends S3OperationLease {
  _BusyLease(this.held) : super(android: false);

  final bool Function() held;

  @override
  Future<bool> acquire() async => held() ? false : super.acquire();
}
