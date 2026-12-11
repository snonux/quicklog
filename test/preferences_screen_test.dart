import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:quicklog/screens/preferences_screen.dart';
import 'package:quicklog/services/preferences.dart';
import 'package:quicklog/services/s3_retry_scheduler.dart';
import 'package:quicklog/services/s3_session_controller.dart';
import 'package:quicklog/services/scoped_folder_service.dart';
import 'package:quicklog/services/settings_backup.dart';
import 'package:quicklog/services/settings_file_service.dart';

import 'io_pump.dart';

void main() {
  late Directory tmp;
  late String unwritableDir;
  late S3SessionController session;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql-prefs-');
    // A directory can never be created underneath a regular file, so this is an
    // unwritable target on any platform -- and unlike chmod it needs no
    // subprocess, which a widget test's fake clock cannot wait for.
    final blocker = File(p.join(tmp.path, 'blocker'));
    await blocker.writeAsString('not a directory');
    unwritableDir = p.join(blocker.path, 'notes');
    SharedPreferences.setMockInitialValues(<String, Object>{});
    session = S3SessionController();
    await session.load();
  });

  tearDown(() async {
    session.dispose();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> pumpPrefs(WidgetTester tester, String directory) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.Directory': directory,
    });
    await tester.pumpWidget(
      MaterialApp(home: PreferencesScreen(session: session)),
    );
    await pumpWithIo(tester);
  }

  testWidgets('no warning when the configured directory is writable', (
    tester,
  ) async {
    // The bug this guards: the warning used to be driven by the All files
    // access permission, so a default install -- whose directory is the
    // app-owned folder that needs no permission at all -- always showed an
    // error card even though logging worked perfectly.
    await pumpPrefs(tester, tmp.path);

    expect(find.text('Cannot write to this folder'), findsNothing);
    expect(find.byIcon(Icons.folder_off), findsNothing);
  });

  testWidgets('revoked scoped folder shows recovery and picker replaces it', (
    tester,
  ) async {
    const channel = MethodChannel('org.buetow.quicklog/saf');
    const notesChannel = MethodChannel('org.buetow.quicklog/saf-notes');
    const oldUri = 'content://notes/tree/old';
    const newUri = 'content://notes/tree/new';
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.Directory': unwritableDir,
      'flutter.ScopedTreeUri': oldUri,
      'flutter.ScopedTreeName': 'Old vault',
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'pickTree') {
        return <String, String>{'uri': newUri, 'name': 'New vault'};
      }
      throw MissingPluginException();
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      notesChannel,
      (call) async {
        if (call.method == 'list') {
          final uri = (call.arguments as Map)['treeUri'];
          if (uri == oldUri) {
            throw PlatformException(code: 'access_denied', message: 'Revoked');
          }
          return <String>[];
        }
        throw MissingPluginException();
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        notesChannel,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PreferencesScreen(
          session: session,
          scopedFolderService: const ScopedFolderService(channel: channel),
        ),
      ),
    );
    await pumpWithIo(tester);
    expect(find.text('Selected folder is unavailable'), findsOneWidget);
    expect(find.text('Cannot write to this folder'), findsNothing);
    await tester.tap(find.text('Selected folder is unavailable'));
    await pumpWithIo(tester);
    expect(find.text('Selected folder is unavailable'), findsNothing);
    expect(find.textContaining('Selected folder: New vault'), findsOneWidget);
  });

  testWidgets('no warning for a directory that does not exist yet', (
    tester,
  ) async {
    // The GrapheneOS Storage Scopes flow in docs/installation.md: point at a
    // folder that is not there yet and let Quicklog create it on first write.
    await pumpPrefs(tester, p.join(tmp.path, 'Vault', 'Quicklog'));

    expect(find.text('Cannot write to this folder'), findsNothing);
  });

  testWidgets('warns when the configured directory cannot be written to', (
    tester,
  ) async {
    await pumpPrefs(tester, unwritableDir);

    expect(find.text('Cannot write to this folder'), findsOneWidget);
    expect(find.byIcon(Icons.folder_off), findsOneWidget);
  });

  testWidgets('Android 10 warning requests the runtime storage permission', (
    tester,
  ) async {
    const channel = MethodChannel('org.buetow.quicklog/share');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'storageApiLevel') return 29;
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await pumpPrefs(tester, unwritableDir);
    expect(
      find.textContaining('Storage permission for this folder on Android 7–10'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cannot write to this folder'));
    await pumpWithIo(tester);
    expect(calls, contains('requestStorageAccess'));
    expect(
      find.text('Cannot write to this folder'),
      findsOneWidget,
      reason: 'a denied grant must leave the real write warning visible',
    );
  });

  testWidgets('Android 11 warning links to All files access', (tester) async {
    const channel = MethodChannel('org.buetow.quicklog/share');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return call.method == 'storageApiLevel' ? 30 : null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await pumpPrefs(tester, unwritableDir);
    expect(
      find.textContaining('All files access for this folder on Android 11+'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cannot write to this folder'));
    await pumpWithIo(tester);
    expect(calls, contains('requestStorageAccess'));
  });

  testWidgets('storage settings failure is explained to the user', (
    tester,
  ) async {
    const channel = MethodChannel('org.buetow.quicklog/share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'storageApiLevel') return 30;
      throw PlatformException(
        code: 'no_settings',
        message: 'Storage settings are unavailable.',
      );
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await pumpPrefs(tester, unwritableDir);
    await tester.tap(find.text('Cannot write to this folder'));
    await tester.pump();
    expect(find.text('Storage settings are unavailable.'), findsOneWidget);
  });

  testWidgets('the directory field and auto-log toggle still load', (
    tester,
  ) async {
    await pumpPrefs(tester, tmp.path);

    expect(find.text('Preferences'), findsOneWidget);
    expect(find.text(tmp.path), findsOneWidget);
    expect(find.text('Auto-log shared text'), findsOneWidget);
    expect(find.text('Local only'), findsOneWidget);
    expect(find.text('S3 only'), findsOneWidget);
  });

  // Back pressed while the spinner shows: _load used to resume afterwards and
  // write into the disposed text controllers.
  testWidgets('leaving before the settings load writes nothing after dispose', (
    tester,
  ) async {
    final directory = Completer<String>();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => PreferencesScreen(
            session: session,
            preferences: _ScriptedPreferences(
              directory: () => directory.future,
            ),
          ),
        ),
      ),
    );
    // The spinner animates forever, so pump past the route transition
    // instead of settling.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PreferencesScreen), findsNothing);
    directory.complete(tmp.path);
    await pumpWithIo(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a load error is shown instead of an endless spinner', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PreferencesScreen(
          session: session,
          preferences: _ScriptedPreferences(
            directory: () async =>
                throw const FileSystemException('No home directory'),
          ),
        ),
      ),
    );
    await pumpWithIo(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Cannot load settings'), findsOneWidget);
    expect(find.textContaining('No home directory'), findsOneWidget);
  });

  // Save used to drop _persist's Future: a throw there neither popped the
  // screen nor told the user, with the settings half-written.
  testWidgets('a Save that fails is reported and keeps the screen open', (
    tester,
  ) async {
    final scheduler = S3RetryScheduler(
      retry: () async {},
      jobs: _ThrowingJobs(),
      android: true,
    );
    S3RetryScheduler.current = scheduler;
    addTearDown(() => S3RetryScheduler.current = null);
    addTearDown(scheduler.dispose);
    await pumpPrefs(tester, tmp.path);
    await tester.tap(find.byTooltip('Save'));
    await pumpWithIo(tester);
    expect(find.text('Save failed'), findsOneWidget);
    expect(find.text('cancel failed'), findsOneWidget);
    expect(find.text('Preferences'), findsOneWidget);
  });

  // Negative: a Save that succeeds pops the screen and shows no failure.
  testWidgets('a successful Save pops without a failure dialog', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.Directory': tmp.path,
    });
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => PreferencesScreen(session: session),
        ),
      ),
    );
    await pumpWithIo(tester);
    await tester.tap(find.byTooltip('Save'));
    await pumpWithIo(tester);
    expect(find.text('Save failed'), findsNothing);
    expect(find.byType(PreferencesScreen), findsNothing);
  });

  group('S3 credentials at Save', () {
    /// Opens Preferences on top of a host page so a successful Save (which
    /// pops) is observable, with S3 only chosen and the keys as given.
    Future<void> saveS3Only(
      WidgetTester tester, {
      required String key,
      required String secret,
    }) async {
      final navigator = GlobalKey<NavigatorState>();
      SharedPreferences.setMockInitialValues(<String, Object>{
        'flutter.Directory': tmp.path,
      });
      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigator, home: const SizedBox()),
      );
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => PreferencesScreen(session: session),
          ),
        ),
      );
      await pumpWithIo(tester);
      await tester.tap(find.text('S3 only'));
      await tester.pump();
      // The S3 fields are built lazily below the fold.
      for (final (field, value) in [
        ('prefs.s3AccessKeyId', key),
        ('prefs.s3SecretAccessKey', secret),
      ]) {
        final finder = find.byKey(ValueKey(field));
        await tester.scrollUntilVisible(
          finder,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.enterText(finder, value);
      }
      await tester.tap(find.byTooltip('Save'));
      await pumpWithIo(tester);
    }

    Future<StorageMode?> savedMode(WidgetTester tester) =>
        tester.runAsync(() => PreferencesService().storageMode());

    // Blank keys used to be stored, after which every save and resolve()
    // armed the degrade window ("S3 unavailable") instead of Save refusing.
    testWidgets('S3 only with blank keys is refused and nothing is saved', (
      tester,
    ) async {
      await saveS3Only(tester, key: '  ', secret: '');
      expect(
        find.text('Invalid S3 settings: access key and secret are required'),
        findsOneWidget,
      );
      expect(find.byType(PreferencesScreen), findsOneWidget);
      expect(await savedMode(tester), StorageMode.local);
      expect(session.preferredMode, StorageMode.local);
    });

    // Negative: with both keys filled in the same Save goes through.
    testWidgets('S3 only with both keys saves and pops', (tester) async {
      await saveS3Only(tester, key: 'AKIA', secret: 'secret');
      expect(find.textContaining('Invalid S3 settings'), findsNothing);
      expect(find.byType(PreferencesScreen), findsNothing);
      expect(await savedMode(tester), StorageMode.s3);
    });
  });

  group('export / import with a system file dialog', () {
    late _FakeSettingsFiles files;

    Future<void> pumpWithFiles(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      files = _FakeSettingsFiles();
      SharedPreferences.setMockInitialValues(<String, Object>{
        'flutter.Directory': tmp.path,
      });
      await tester.pumpWidget(
        MaterialApp(
          home: PreferencesScreen(session: session, settingsFiles: files),
        ),
      );
      await pumpWithIo(tester);
    }

    Future<void> tapButton(WidgetTester tester, String label) async {
      final finder = find.text(label);
      await tester.scrollUntilVisible(
        finder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(finder);
      await pumpWithIo(tester);
    }

    testWidgets('shows the secrets warning next to the backup buttons', (
      tester,
    ) async {
      await pumpWithFiles(tester);
      expect(find.text('The export file contains secrets'), findsOneWidget);
      expect(find.text('Export settings'), findsOneWidget);
      expect(find.text('Import settings'), findsOneWidget);
    });

    testWidgets('cancelling the warning writes nothing', (tester) async {
      await pumpWithFiles(tester);
      await tapButton(tester, 'Export settings');
      await tester.tap(find.text('Cancel'));
      await pumpWithIo(tester);
      expect(files.saved, isNull);
    });

    testWidgets('export hands the dialog a dated name and valid JSON', (
      tester,
    ) async {
      await pumpWithFiles(tester);
      await tapButton(tester, 'Export settings');
      await tester.tap(find.widgetWithText(FilledButton, 'Export'));
      await pumpWithIo(tester);
      expect(
        files.suggestedName,
        matches(RegExp(r'^quicklog-settings-\d{6}\.json$')),
      );
      final backup = decodeSettingsBackup(files.saved!);
      expect(backup.settings.storageMode, StorageMode.local);
      expect(backup.settings.directory, tmp.path);
      expect(
        find.text('Settings exported to content://picked.json'),
        findsOneWidget,
      );
    });

    testWidgets('cancelling the file dialog is silent', (tester) async {
      await pumpWithFiles(tester);
      files.cancel = true;
      await tapButton(tester, 'Import settings');
      expect(find.text('Import failed'), findsNothing);
      expect(find.text('Import settings'), findsOneWidget);
    });

    testWidgets('a newer format version is refused with a clear message', (
      tester,
    ) async {
      await pumpWithFiles(tester);
      files.toOpen =
          '{"app":"org.buetow.quicklog","format":"quicklog-settings",'
          '"formatVersion":99,"settings":{}}';
      await tapButton(tester, 'Import settings');
      expect(find.text('Import failed'), findsOneWidget);
      expect(find.textContaining('Update Quicklog'), findsOneWidget);
    });

    testWidgets('a picker error is shown, not swallowed', (tester) async {
      await pumpWithFiles(tester);
      files.error = PlatformException(
        code: 'no_picker',
        message: 'No file manager app is available.',
      );
      await tapButton(tester, 'Import settings');
      expect(find.text('No file manager app is available.'), findsOneWidget);
    });

    testWidgets('declining the import confirmation keeps settings', (
      tester,
    ) async {
      await pumpWithFiles(tester);
      files.toOpen = encodeSettingsBackup(
        const QuicklogSettings(storageMode: StorageMode.s3),
        exportedAt: DateTime.utc(2026),
      );
      await tapButton(tester, 'Import settings');
      expect(
        find.textContaining('Replace the current settings'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await pumpWithIo(tester);
      expect(session.preferredMode, StorageMode.local);
    });

    // The scheduler refresh runs after every imported field is written. A
    // WorkManager error there used to surface as 'Import failed' while the
    // form kept the old values, so Save would write them back over the import.
    testWidgets('a retry scheduler error does not fail a written import', (
      tester,
    ) async {
      final scheduler = S3RetryScheduler(
        retry: () async {},
        jobs: _ThrowingJobs(),
        android: true,
      );
      S3RetryScheduler.current = scheduler;
      addTearDown(scheduler.dispose);
      await pumpWithFiles(tester);
      files.toOpen = encodeSettingsBackup(
        // S3 mode so the endpoint field is on screen to check.
        const QuicklogSettings(
          storageMode: StorageMode.s3,
          s3Endpoint: 'https://imported.example',
          s3Region: 'garage',
          s3Bucket: 'notes',
          s3AccessKeyId: 'key',
          s3SecretAccessKey: 'secret',
        ),
        exportedAt: DateTime.utc(2026),
      );
      await tapButton(tester, 'Import settings');
      await tester.tap(find.widgetWithText(FilledButton, 'Import'));
      await pumpWithIo(tester);
      expect(find.text('Import failed'), findsNothing);
      expect(
        find.textContaining('retry schedule could not be updated'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(TextField, 'https://imported.example'),
        findsOneWidget,
      );
    });

    // Negative: a refused file (validated before any write) still reports
    // 'Import failed' and leaves the stored endpoint untouched.
    testWidgets('an invalid S3 import still fails and writes nothing', (
      tester,
    ) async {
      await pumpWithFiles(tester);
      files.toOpen = encodeSettingsBackup(
        const QuicklogSettings(
          storageMode: StorageMode.s3,
          s3Endpoint: 'not a url',
        ),
        exportedAt: DateTime.utc(2026),
      );
      await tapButton(tester, 'Import settings');
      await tester.tap(find.widgetWithText(FilledButton, 'Import'));
      await pumpWithIo(tester);
      expect(find.text('Import failed'), findsOneWidget);
      expect(find.textContaining('Invalid S3 settings'), findsOneWidget);
      expect(session.preferredMode, StorageMode.local);
    });
  });
}

/// Real preferences, except that [directory] runs the given callback so a test
/// can hold the first await of the screen's load open or make it throw.
class _ScriptedPreferences extends PreferencesService {
  _ScriptedPreferences({required Future<String> Function() directory})
    : _directory = directory;

  final Future<String> Function() _directory;

  @override
  Future<String> directory() => _directory();
}

/// A job queue whose WorkManager calls fail, like a platform channel error.
class _ThrowingJobs implements S3RetryJobQueue {
  @override
  Future<void> cancel() async =>
      throw PlatformException(code: 'workmanager', message: 'cancel failed');

  @override
  Future<void> enqueue({
    required String identity,
    required DateTime due,
    required Duration delay,
  }) async =>
      throw PlatformException(code: 'workmanager', message: 'enqueue failed');
}

class _FakeSettingsFiles implements SettingsFileGateway {
  String? saved;
  String? suggestedName;
  String? toOpen;
  bool cancel = false;
  Object? error;

  @override
  Future<String?> save({
    required String suggestedName,
    required String content,
  }) async {
    if (error != null) throw error!;
    if (cancel) return null;
    this.suggestedName = suggestedName;
    saved = content;
    return 'content://picked.json';
  }

  @override
  Future<String?> open() async {
    if (error != null) throw error!;
    if (cancel) return null;
    return toOpen;
  }
}
