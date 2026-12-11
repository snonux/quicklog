import 'dart:async';
import 'dart:io' show FileSystemException, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../services/active_note_store.dart';
import '../services/preferences.dart';
import '../services/s3_config.dart';
import '../services/s3_note_store.dart';
import '../services/s3_object_client.dart';
import '../services/s3_session_controller.dart';
import '../services/s3_retry_schedule.dart';
import '../services/s3_retry_scheduler.dart';
import '../services/saf_note_store.dart';
import '../services/scoped_folder_service.dart';
import '../services/settings_backup.dart';
import '../services/settings_file_service.dart';
import '../services/storage.dart';
import '../services/storage_access_service.dart';

class PreferencesScreen extends StatefulWidget {
  const PreferencesScreen({
    super.key,
    this.session,
    this.activeStore,
    this.preferences,
    this.s3ClientFactory,
    this.settingsFiles,
    this.scopedFolderService,
  });

  /// Optional override for tests; defaults to the process-wide session.
  final S3SessionController? session;

  /// Optional override for tests (inject fake S3 factory).
  final ActiveNoteStore? activeStore;

  /// Optional override for tests; defaults to a fresh [PreferencesService].
  /// The running app passes the instance created in `main`.
  final PreferencesService? preferences;

  /// Optional client factory for "Test connection" (defaults to Minio).
  /// Injected in tests so the probe never hits the network or prefs.
  final S3ObjectClientFactory? s3ClientFactory;

  /// Where Export / Import settings save and read the file. Defaults to the
  /// Android system file dialogs, or a typed path elsewhere (Linux).
  final SettingsFileGateway? settingsFiles;
  final ScopedFolderService? scopedFolderService;

  @override
  State<PreferencesScreen> createState() => _PreferencesScreenState();
}

class _PreferencesScreenState extends State<PreferencesScreen>
    with WidgetsBindingObserver {
  late final PreferencesService _prefs =
      widget.preferences ?? PreferencesService();
  final TextEditingController _dirController = TextEditingController();
  final TextEditingController _endpointController = TextEditingController();
  final TextEditingController _regionController = TextEditingController();
  final TextEditingController _bucketController = TextEditingController();
  final TextEditingController _accessKeyController = TextEditingController();
  final TextEditingController _secretController = TextEditingController();
  bool _autoLog = false;
  StorageMode _storageMode = StorageMode.local;
  List<int> _retryMinutes = [];
  bool _retryInBackground = false;
  bool _loaded = false;
  // Set when the initial load threw; the screen shows it instead of spinning.
  Object? _loadError;
  bool _testing = false;
  // Whether the configured directory is actually writable -- not whether the
  // All files access permission is held. See canWriteToDirectory().
  bool _directoryWritable = true;
  ScopedFolder? _scopedFolder;
  final Set<String> _unsavedTreeUris = {};
  bool _scopedAccessible = true;
  int? _androidStorageApiLevel;
  bool _transferring = false;
  late final SettingsFileGateway _files =
      widget.settingsFiles ??
      (Platform.isAndroid
          ? const AndroidSettingsFileGateway()
          : PathPromptSettingsFileGateway(
              _promptForPath,
              confirmOverwrite: _confirmOverwrite,
            ));
  ScopedFolderService get _folderPicker =>
      widget.scopedFolderService ?? const ScopedFolderService();

  S3SessionController get _session =>
      widget.session ?? S3SessionController.instance;

  ActiveNoteStore get _active => widget.activeStore ?? ActiveNoteStore.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialLoad());
  }

  /// First load of the form. [_load] itself rethrows (the import path reports
  /// its errors), so here a failure replaces the spinner with the error rather
  /// than escaping to the zone handler and leaving the spinner up forever.
  Future<void> _initialLoad() async {
    try {
      await _load();
    } catch (e) {
      debugPrint('Loading preferences failed: $e');
      if (mounted) setState(() => _loadError = e);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // The user may have just granted access in Settings, so re-probe rather
      // than trust what we found when the screen opened.
      _checkLocalAccess();
    }
  }

  /// Reads every setting into the form. All reads happen before any field is
  /// touched, and the form is only written if the screen is still mounted:
  /// Back pressed during the reads disposes the controllers, and writing to
  /// them afterwards trips debugAssertNotDisposed.
  Future<void> _load() async {
    final directory = await _prefs.directory();
    final folder = await _prefs.scopedFolder();
    final autoLog = await _prefs.autoLogSharedText();
    final storageMode = await _prefs.storageMode();
    final retrySchedule = await _prefs.s3RetrySchedule();
    final retryInBackground = await _prefs.s3RetryInBackground();
    final s3 = await _prefs.s3Config();
    final apiLevel = await StorageAccessService.storageApiLevel();
    if (!mounted) return;
    _dirController.text = directory;
    _scopedFolder = folder == null
        ? null
        : ScopedFolder(folder.uri, folder.name);
    _autoLog = autoLog;
    _storageMode = storageMode;
    _retryMinutes = retrySchedule.minutes.toList();
    _retryInBackground = retryInBackground;
    _endpointController.text = s3.endpoint;
    _regionController.text = s3.region;
    _bucketController.text = s3.bucket;
    _accessKeyController.text = s3.accessKeyId;
    _secretController.text = s3.secretAccessKey;
    _androidStorageApiLevel = apiLevel;
    await _checkLocalAccess();
    if (!mounted) return;
    setState(() => _loaded = true);
  }

  Future<void> _checkLocalAccess() async {
    final folder = _scopedFolder;
    if (folder == null) {
      final writable = await canWriteToDirectory(_dirController.text);
      if (mounted) setState(() => _directoryWritable = writable);
      return;
    }
    var accessible = true;
    try {
      await SafNoteStore(folder.uri).list();
    } catch (_) {
      accessible = false;
    }
    if (mounted) setState(() => _scopedAccessible = accessible);
  }

  Future<void> _pickScopedFolder() async {
    ScopedFolder? picked;
    try {
      picked = await _folderPicker.pick();
      if (picked == null) return;
      final saved = await _prefs.scopedFolder();
      if (picked.uri != saved?.uri) _unsavedTreeUris.add(picked.uri);
      if (!mounted) {
        if (_unsavedTreeUris.remove(picked.uri)) await _releaseTree(picked.uri);
        return;
      }
      await SafNoteStore(picked.uri).list();
      if (!mounted) {
        if (_unsavedTreeUris.remove(picked.uri)) await _releaseTree(picked.uri);
        return;
      }
      for (final uri in _unsavedTreeUris.toList()) {
        if (uri != picked.uri) {
          _unsavedTreeUris.remove(uri);
          await _releaseTree(uri);
        }
      }
      setState(() {
        _scopedFolder = picked;
        _scopedAccessible = true;
      });
    } catch (e) {
      if (picked != null && _unsavedTreeUris.remove(picked.uri)) {
        await _releaseTree(picked.uri);
      }
      await _showFailure('Cannot use selected folder', e);
    }
  }

  Future<void> _releaseTree(String uri) async {
    try {
      await _folderPicker.release(uri);
    } catch (e, st) {
      FlutterError.reportError(FlutterErrorDetails(exception: e, stack: st));
    }
  }

  S3Config _readS3Config() {
    return S3Config.fromRaw(
      endpoint: _endpointController.text,
      region: _regionController.text,
      bucket: _bucketController.text,
      accessKeyId: _accessKeyController.text,
      secretAccessKey: _secretController.text,
    );
  }

  Future<void> _requestStorageAccess() async {
    try {
      await StorageAccessService.requestStorageAccess();
      final writable = await canWriteToDirectory(_dirController.text);
      if (mounted) setState(() => _directoryWritable = writable);
    } on PlatformException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(error.message ?? 'Cannot open storage permissions.'),
        ),
      );
    }
  }

  Future<void> _resetToDefault() async {
    _dirController.text = await defaultLogDirectory();
    setState(() => _scopedFolder = null);
  }

  void _useQuickSwitchDirectory(String path) {
    _dirController.text = path;
    setState(() => _scopedFolder = null);
  }

  Future<void> _persist() async {
    final previous = await _prefs.scopedFolder();
    await _prefs.setDirectory(_dirController.text);
    final folder = _scopedFolder;
    if (folder == null) {
      await _prefs.clearScopedFolder();
    } else {
      await _prefs.setScopedFolder(folder.uri, folder.name);
      _unsavedTreeUris.remove(folder.uri);
    }
    if (previous != null && previous.uri != folder?.uri) {
      await _releaseTree(previous.uri);
    }
    for (final uri in _unsavedTreeUris.toList()) {
      _unsavedTreeUris.remove(uri);
      await _releaseTree(uri);
    }
    await _prefs.setAutoLogSharedText(_autoLog);
    await _prefs.setS3Config(_readS3Config());
    await _prefs.setS3RetrySchedule(S3RetrySchedule(_retryMinutes));
    await _prefs.setS3RetryInBackground(_retryInBackground);
    await _session.setPreferredMode(_storageMode);
    _active.bindSessionProbe();
    await S3RetryScheduler.current?.refresh(replace: true);
  }

  /// Guards every path that persists the form ([_save], [_exportSettings]):
  /// while S3 is in use, settings no client can be built from are refused
  /// with a snackbar instead of surfacing later as a broken S3 listing.
  /// Returns true when the form may be persisted.
  bool _s3SettingsPersistable() {
    final problem = MinioS3ObjectClient.settingsError(
      _readS3Config(),
      usesS3: _storageMode.writesToS3,
    );
    if (problem == null) return true;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Invalid S3 settings: $problem'),
        backgroundColor: Colors.red,
      ),
    );
    return false;
  }

  Future<void> _addRetryTime() async {
    final selected = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
    );
    if (selected == null || !mounted) return;
    setState(() {
      _retryMinutes = S3RetrySchedule([
        ..._retryMinutes,
        selected.hour * 60 + selected.minute,
      ]).minutes.toList();
    });
  }

  Future<void> _save() async {
    if (!_s3SettingsPersistable()) return;
    if (_scopedFolder != null && !_scopedAccessible) {
      await _showFailure(
        'Folder access expired',
        'Select the folder again, or switch to a path before saving.',
      );
      return;
    }
    // A throw here (e.g. the retry scheduler refresh) used to escape the
    // dropped onPressed Future: no pop, no message. Report it and stay open so
    // the user knows settings may be partly written and can press Save again.
    try {
      await _persist();
    } catch (e) {
      await _showFailure('Save failed', e);
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  SettingsBackupService get _backup =>
      SettingsBackupService(preferences: _prefs, session: _session);

  Future<void> _exportSettings() async {
    // Export saves the form first; refuse before asking to confirm.
    if (!_s3SettingsPersistable()) return;
    if (_scopedFolder != null && !_scopedAccessible) {
      await _showFailure(
        'Folder access expired',
        'Select the folder again, or switch to a path before exporting.',
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber),
        title: const Text('Export settings'),
        content: const Text(
          'The settings shown here are saved first, then written to a file. '
          'The file contains your S3 access key ID and secret access key in '
          'plain text: anyone who gets it can use your bucket. Keep it '
          'somewhere private and delete it once restored.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Export'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _transferring = true);
    try {
      await _persist();
      final json = await _backup.exportJson();
      final where = await _files.save(
        suggestedName: suggestedSettingsFileName(DateTime.now()),
        content: json,
      );
      if (where == null || !mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Settings exported to $where')));
    } catch (e) {
      await _showFailure('Export failed', e);
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  Future<void> _importSettings() async {
    setState(() => _transferring = true);
    try {
      final text = await _files.open();
      if (text == null || !mounted) return;
      final backup = decodeSettingsBackup(text);
      if (!await _confirmImport(backup) || !mounted) return;
      final scheduleError = await _applyImport(backup.settings);
      if (!mounted) return;
      final folderNote = backup.settings.scopedFolderNeedsSelection == true
          ? ' Select the scoped folder again in Preferences.'
          : '';
      final scheduleNote = scheduleError == null
          ? ''
          : ' The S3 retry schedule could not be updated; press Save to retry.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Settings imported.$folderNote$scheduleNote')),
      );
    } catch (e) {
      await _showFailure('Import failed', e);
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  /// Applies [settings] and brings the form back in line with storage.
  ///
  /// Once apply may have written anything the form is reloaded, even if a
  /// later step threw: a form showing pre-import values would let Save write
  /// them back over the import. Only [SettingsImportException] (raised by
  /// validation before any write) skips the reload, so a refused file keeps
  /// the user's unsaved edits. Returns apply's retry schedule error, if any.
  Future<Object?> _applyImport(QuicklogSettings settings) async {
    final oldFolder = await _prefs.scopedFolder();
    var resync = true;
    try {
      final scheduleError = await _backup.apply(settings);
      // The snackbar tells the user; the platform error is only for logcat.
      if (scheduleError != null) {
        debugPrint('S3 retry schedule refresh after import: $scheduleError');
      }
      return scheduleError;
    } on SettingsImportException {
      resync = false;
      rethrow;
    } finally {
      if (resync) await _resyncAfterImport(oldFolder?.uri);
    }
  }

  /// Releases tree grants the import made obsolete, rebinds the storage probe
  /// and reloads the form from preferences.
  Future<void> _resyncAfterImport(String? oldFolderUri) async {
    if (oldFolderUri != null && await _prefs.scopedFolder() == null) {
      await _releaseTree(oldFolderUri);
    }
    for (final uri in _unsavedTreeUris.toList()) {
      _unsavedTreeUris.remove(uri);
      await _releaseTree(uri);
    }
    _active.bindSessionProbe();
    await _load();
  }

  Future<bool> _confirmImport(SettingsBackup backup) async {
    final exportedAt = backup.exportedAt;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Import settings'),
        content: Text(
          'Replace the current settings with the ones in this file'
          '${exportedAt == null ? '' : ' (exported ${exportedAt.toLocal()})'}?'
          ' Unsaved changes on this screen are discarded.'
          '${backup.settings.scopedFolderNeedsSelection == true ? ' The scoped folder grant cannot be imported; select that folder again after import.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Import'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  /// The user-facing text for [error], shared by [_showFailure] and the
  /// load-error view.
  static String _describe(Object error) => switch (error) {
    SettingsImportException(:final message) => message,
    FileSystemException(:final message, :final osError) =>
      osError == null ? message : '$message: ${osError.message}',
    PlatformException(:final message, :final code) => message ?? code,
    _ => '$error',
  };

  Future<void> _showFailure(String title, Object error) async {
    if (!mounted) return;
    final message = _describe(error);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<bool> _confirmOverwrite(String path) async {
    final replace = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Replace existing file?'),
        content: Text('$path already exists. Replace it with this export?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Replace'),
          ),
        ],
      ),
    );
    return replace ?? false;
  }

  Future<String?> _promptForPath({
    required bool forSave,
    required String initialPath,
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) =>
          _SettingsPathDialog(forSave: forSave, initialPath: initialPath),
    );
  }

  Future<void> _testConnection() async {
    setState(() => _testing = true);
    try {
      final config = _readS3Config();
      if (!config.hasCredentials) {
        throw StateError('Enter access key and secret first.');
      }
      // Probe in-memory only — never persist secrets before Save.
      final factory = widget.s3ClientFactory ?? ((c) => MinioS3ObjectClient(c));
      final store = S3NoteStore(factory(config));
      await store.probe();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('S3 connection OK.')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('S3 test failed: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final uri in _unsavedTreeUris) {
      unawaited(_releaseTree(uri));
    }
    _dirController.dispose();
    _endpointController.dispose();
    _regionController.dispose();
    _bucketController.dispose();
    _accessKeyController.dispose();
    _secretController.dispose();
    super.dispose();
  }

  /// Shown in place of the spinner when [_initialLoad] failed. The app bar
  /// keeps Back available; there is no Save, since the form was never filled.
  Widget _buildLoadError(Object error) {
    return Scaffold(
      appBar: AppBar(title: const Text('Preferences')),
      body: ListTile(
        leading: const Icon(Icons.error_outline),
        title: const Text('Cannot load settings'),
        subtitle: Text(_describe(error)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loadError = _loadError;
    if (loadError != null) return _buildLoadError(loadError);
    if (!_loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('Preferences'),
        actions: [
          IconButton(
            tooltip: 'Save',
            icon: const Icon(Icons.check),
            onPressed: () => unawaited(_save()),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (_scopedFolder != null && !_scopedAccessible) ...[
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(
                leading: const Icon(Icons.folder_off),
                title: const Text('Selected folder is unavailable'),
                subtitle: const Text(
                  'Access may have been revoked. Select the folder again to restore access.',
                ),
                onTap: Platform.isAndroid || widget.scopedFolderService != null
                    ? _pickScopedFolder
                    : null,
              ),
            ),
          ],
          if (_scopedFolder == null && !_directoryWritable) ...[
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(
                leading: const Icon(Icons.folder_off),
                title: const Text('Cannot write to this folder'),
                subtitle: Text(storageAccessWarning(_androidStorageApiLevel)),
                onTap: _androidStorageApiLevel == null
                    ? null
                    : _requestStorageAccess,
              ),
            ),
            const SizedBox(height: 12),
          ],
          const Text(
            'Directory:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          TextField(
            key: const ValueKey('prefs.directory'),
            controller: _dirController,
            onChanged: (_) => setState(() => _scopedFolder = null),
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopupMenuButton<String>(
                    tooltip: 'Quick switch directory',
                    icon: const Icon(Icons.bolt),
                    onSelected: _useQuickSwitchDirectory,
                    itemBuilder: (context) => [
                      for (final d in quickSwitchDirectories)
                        PopupMenuItem(value: d.path, child: Text(d.label)),
                    ],
                  ),
                  IconButton(
                    tooltip: 'Reset to default',
                    icon: const Icon(Icons.restore),
                    onPressed: _resetToDefault,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (Platform.isAndroid || widget.scopedFolderService != null)
            OutlinedButton.icon(
              onPressed: _pickScopedFolder,
              icon: const Icon(Icons.create_new_folder_outlined),
              label: Text(
                _scopedFolder == null
                    ? 'Choose folder with Android picker'
                    : 'Selected folder: ${_scopedFolder!.name} (change)',
              ),
            ),
          if (_scopedFolder != null)
            const Text(
              'Android grants access only to this folder. Re-select it here if access is revoked.',
            ),
          const SizedBox(height: 8),
          Text(
            _storageMode == StorageMode.local
                ? 'Notes are written here as Markdown files.'
                : _storageMode == StorageMode.both
                ? 'Every note is written here and mirrored to S3.'
                : 'S3 only keeps no notes here. Every note in this folder, '
                      'old or new, is uploaded to S3 and then deleted here; '
                      'new notes land here only while S3 is unavailable.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          const Text('Storage:', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          SegmentedButton<StorageMode>(
            segments: const [
              ButtonSegment(
                value: StorageMode.local,
                label: Text('Local only'),
                icon: Icon(Icons.folder),
              ),
              ButtonSegment(
                value: StorageMode.s3,
                label: Text('S3 only'),
                icon: Icon(Icons.cloud),
              ),
              ButtonSegment(
                value: StorageMode.both,
                label: Text('Local + S3'),
                icon: Icon(Icons.cloud_done),
              ),
            ],
            selected: {_storageMode},
            onSelectionChanged: (selected) {
              setState(() => _storageMode = selected.single);
            },
          ),
          const SizedBox(height: 8),
          Text(switch (_storageMode) {
            StorageMode.local =>
              'Notes stay on this device as Markdown files. Default.',
            StorageMode.s3 =>
              'Notes go to a user-configured S3 endpoint only. On failure '
                  'the app falls back to local until you retry or the '
                  'degrade window ends. Every note already in the local '
                  'directory is moved to S3 too: uploaded, then deleted '
                  'from this device. Credentials stay on this device; '
                  'nothing is telemetried.',
            StorageMode.both =>
              'Every note is written to this directory and to S3. If S3 '
                  'is unavailable the note is still saved locally. '
                  'Credentials stay on this device; nothing is telemetried.',
          }, style: Theme.of(context).textTheme.bodySmall),
          if (_storageMode.writesToS3) ...[
            const SizedBox(height: 16),
            const Text(
              'S3 endpoint:',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('prefs.s3Endpoint'),
              controller: _endpointController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: kDefaultS3Endpoint,
              ),
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 12),
            const Text(
              'Region:',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('prefs.s3Region'),
              controller: _regionController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: kDefaultS3Region,
              ),
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 12),
            const Text(
              'Bucket:',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('prefs.s3Bucket'),
              controller: _bucketController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: kDefaultS3Bucket,
              ),
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 12),
            const Text(
              'Access key ID:',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('prefs.s3AccessKeyId'),
              controller: _accessKeyController,
              decoration: const InputDecoration(border: OutlineInputBorder()),
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 12),
            const Text(
              'Secret access key:',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('prefs.s3SecretAccessKey'),
              controller: _secretController,
              decoration: const InputDecoration(border: OutlineInputBorder()),
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 8),
            Text(
              'On a laptop, paste values from ~/.config/garage/quicklog.env. '
              'Secrets are stored only in on-device preferences and are never logged.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: _testing ? null : _testConnection,
                icon: _testing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering),
                label: Text(_testing ? 'Testing…' : 'Test connection'),
              ),
            ),
          ],
          if (_storageMode == StorageMode.s3) ...[
            const SizedBox(height: 16),
            const Text(
              'Retry local notes daily',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              Platform.isAndroid && _retryInBackground
                  ? 'Retries pending local notes even when Quicklog is closed. Android may delay retries to save battery. Times use your device time zone.'
                  : 'Retries pending local notes while Quicklog is open. Times use your device time zone.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('prefs.retryInBackground'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Retry while Quicklog is closed'),
              subtitle: Text(
                Platform.isAndroid
                    ? 'Optional background retries; Android may delay them.'
                    : 'Background retries are supported on Android. Desktop retries run while Quicklog is open.',
              ),
              value: _retryInBackground,
              onChanged: Platform.isAndroid
                  ? (value) => setState(() => _retryInBackground = value)
                  : null,
            ),
            if (_retryMinutes.isEmpty) const Text('No scheduled retries'),
            Wrap(
              spacing: 8,
              children: [
                for (final minute in _retryMinutes)
                  InputChip(
                    key: ValueKey('prefs.retryTime.$minute'),
                    label: Text(S3RetrySchedule.formatMinute(minute)),
                    onDeleted: () =>
                        setState(() => _retryMinutes.remove(minute)),
                  ),
              ],
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const ValueKey('prefs.addRetryTime'),
                onPressed: _addRetryTime,
                icon: const Icon(Icons.add),
                label: const Text('Add retry time'),
              ),
            ),
          ],
          const SizedBox(height: 16),
          SwitchListTile(
            title: const Text('Auto-log shared text'),
            subtitle: const Text(
              'When enabled, text shared from other apps is logged immediately '
              'instead of prefilled into the editor.',
            ),
            value: _autoLog,
            onChanged: (v) => setState(() => _autoLog = v),
          ),
          const Divider(height: 32),
          const Text('Backup:', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text(
            'Export every setting to a file you choose, and import it later '
            '(e.g. after reinstalling) to restore them. Notes are not '
            'included; they live in the log directory or bucket.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Card(
            color: Theme.of(context).colorScheme.tertiaryContainer,
            child: const ListTile(
              leading: Icon(Icons.key),
              title: Text('The export file contains secrets'),
              subtitle: Text(
                'Your S3 access key and secret are stored in it in plain '
                'text. Keep it private.',
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _transferring ? null : _exportSettings,
                icon: const Icon(Icons.upload_file),
                label: const Text('Export settings'),
              ),
              OutlinedButton.icon(
                onPressed: _transferring ? null : _importSettings,
                icon: const Icon(Icons.download),
                label: const Text('Import settings'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Path entry for Export / Import settings on desktop, where there is no
/// system file dialog to lean on. Owns its controller so it outlives the
/// dialog's closing animation.
class _SettingsPathDialog extends StatefulWidget {
  const _SettingsPathDialog({required this.forSave, required this.initialPath});

  final bool forSave;
  final String initialPath;

  @override
  State<_SettingsPathDialog> createState() => _SettingsPathDialogState();
}

class _SettingsPathDialogState extends State<_SettingsPathDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialPath,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.forSave
            ? 'Export settings to file'
            : 'Import settings from file',
      ),
      content: TextField(
        key: const ValueKey('settingsPathField'),
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(
          border: OutlineInputBorder(),
          labelText: 'File path',
        ),
        autocorrect: false,
        enableSuggestions: false,
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.forSave ? 'Save' : 'Open'),
        ),
      ],
    );
  }
}
