import 'dart:convert';

import 'preferences.dart';
import 's3_config.dart';
import 's3_object_client.dart';
import 's3_retry_schedule.dart';
import 's3_retry_scheduler.dart';
import 's3_session_controller.dart';
import 'storage.dart';

/// Identifies a Quicklog settings export. Matches the Android application id
/// so a file from one of the sibling apps is recognised as foreign.
const String kSettingsAppId = 'org.buetow.quicklog';

/// Marks the JSON document as a settings export (as opposed to, say, a note).
const String kSettingsFormat = 'quicklog-settings';

/// Bump when the layout of `settings` changes incompatibly. Readers accept any
/// version up to their own and reject newer ones with a clear message; adding
/// keys does not need a bump, because unknown keys are ignored on import.
const int kSettingsFormatVersion = 1;

/// A settings file that cannot be imported. [message] is shown to the user
/// as-is, so it says what is wrong in plain words.
class SettingsImportException implements Exception {
  const SettingsImportException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Transferable user settings, in export form. A scoped folder is represented
/// only by [scopedFolderNeedsSelection]; its URI and grant stay on this device.
///
/// A null field means "not in the file": importing leaves the current value
/// alone. That keeps an older, smaller export importable after new settings
/// are added. [directory] uses the empty string for "app default", which is
/// distinct from null.
///
/// Not included: the S3 degrade window (`S3DegradedUntil`) and the dual-write
/// pending repair ids (`DualWritePending`).
/// Those are transient runtime state for this install, not settings to copy.
class QuicklogSettings {
  const QuicklogSettings({
    this.directory,
    this.scopedFolderNeedsSelection,
    this.autoLogSharedText,
    this.storageMode,
    this.s3RetryTimes,
    this.s3RetryInBackground,
    this.s3Endpoint,
    this.s3Region,
    this.s3Bucket,
    this.s3AccessKeyId,
    this.s3SecretAccessKey,
  });

  /// Log directory, or '' for the platform default.
  final String? directory;

  /// A scoped folder was active at export. Its grant cannot travel in JSON.
  final bool? scopedFolderNeedsSelection;
  final bool? autoLogSharedText;
  final StorageMode? storageMode;
  final List<String>? s3RetryTimes;
  final bool? s3RetryInBackground;
  final String? s3Endpoint;
  final String? s3Region;
  final String? s3Bucket;
  final String? s3AccessKeyId;
  final String? s3SecretAccessKey;

  /// True when the export carries S3 credentials in plain text.
  bool get containsSecrets =>
      (s3AccessKeyId ?? '').isNotEmpty || (s3SecretAccessKey ?? '').isNotEmpty;

  Map<String, Object?> toJson() {
    final s3 = <String, Object?>{
      'endpoint': ?s3Endpoint,
      'region': ?s3Region,
      'bucket': ?s3Bucket,
      'accessKeyId': ?s3AccessKeyId,
      'secretAccessKey': ?s3SecretAccessKey,
    };
    return <String, Object?>{
      'directory': ?directory,
      'scopedFolderNeedsSelection': ?scopedFolderNeedsSelection,
      'autoLogSharedText': ?autoLogSharedText,
      'storageMode': ?storageMode?.wireName,
      's3RetryTimes': ?s3RetryTimes,
      's3RetryInBackground': ?s3RetryInBackground,
      if (s3.isNotEmpty) 's3': s3,
    };
  }

  /// Parses the `settings` object of an export. Unknown keys are ignored so
  /// files written by a newer Quicklog still import; a known key with the
  /// wrong type is rejected rather than silently dropped.
  factory QuicklogSettings.fromJson(Map<String, Object?> json) {
    final s3Raw = json['s3'];
    if (s3Raw != null && s3Raw is! Map) {
      throw const SettingsImportException(
        'Invalid settings file: "s3" must be an object.',
      );
    }
    final s3 = s3Raw == null
        ? const <String, Object?>{}
        : Map<String, Object?>.from(s3Raw as Map);
    return QuicklogSettings(
      directory: _optString(json, 'directory'),
      scopedFolderNeedsSelection: _optBool(json, 'scopedFolderNeedsSelection'),
      autoLogSharedText: _optBool(json, 'autoLogSharedText'),
      storageMode: _optStorageMode(json, 'storageMode'),
      s3RetryTimes: _optRetryTimes(json),
      s3RetryInBackground: _optBool(json, 's3RetryInBackground'),
      s3Endpoint: _optString(s3, 'endpoint', prefix: 's3.'),
      s3Region: _optString(s3, 'region', prefix: 's3.'),
      s3Bucket: _optString(s3, 'bucket', prefix: 's3.'),
      s3AccessKeyId: _optString(s3, 'accessKeyId', prefix: 's3.'),
      s3SecretAccessKey: _optString(s3, 'secretAccessKey', prefix: 's3.'),
    );
  }

  static List<String>? _optRetryTimes(Map<String, Object?> json) {
    final raw = json['s3RetryTimes'];
    if (raw == null) return null;
    if (raw is! List || raw.any((time) => time is! String)) {
      throw const SettingsImportException(
        'Invalid settings file: "s3RetryTimes" must be a list of HH:mm times.',
      );
    }
    try {
      return S3RetrySchedule.parse(raw.cast<String>()).times;
    } on FormatException catch (error) {
      throw SettingsImportException('Invalid settings file: ${error.message}');
    }
  }

  static String? _optString(
    Map<String, Object?> json,
    String key, {
    String prefix = '',
  }) {
    final v = json[key];
    if (v == null || v is String) return v as String?;
    throw SettingsImportException(
      'Invalid settings file: "$prefix$key" must be text.',
    );
  }

  static bool? _optBool(Map<String, Object?> json, String key) {
    final v = json[key];
    if (v == null || v is bool) return v as bool?;
    throw SettingsImportException(
      'Invalid settings file: "$key" must be true or false.',
    );
  }

  static StorageMode? _optStorageMode(Map<String, Object?> json, String key) {
    final raw = _optString(json, key);
    if (raw == null) return null;
    for (final mode in StorageMode.values) {
      if (mode.wireName == raw) return mode;
    }
    throw SettingsImportException(
      'Invalid settings file: unknown storage mode "$raw".',
    );
  }
}

/// A decoded, validated settings file.
class SettingsBackup {
  const SettingsBackup({
    required this.settings,
    required this.formatVersion,
    this.exportedAt,
  });

  final QuicklogSettings settings;
  final int formatVersion;

  /// When the file was written, if it says so (informational only).
  final DateTime? exportedAt;
}

/// Serialises [settings] as a versioned, human-readable JSON document.
String encodeSettingsBackup(
  QuicklogSettings settings, {
  required DateTime exportedAt,
}) {
  final doc = <String, Object?>{
    'app': kSettingsAppId,
    'format': kSettingsFormat,
    'formatVersion': kSettingsFormatVersion,
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'containsSecrets': settings.containsSecrets,
    'settings': settings.toJson(),
  };
  return '${const JsonEncoder.withIndent('  ').convert(doc)}\n';
}

/// Parses and validates a settings file. Throws [SettingsImportException]
/// with a user-facing message when the file is not a Quicklog settings export
/// this version can read.
SettingsBackup decodeSettingsBackup(String text) {
  final Object? doc;
  try {
    doc = jsonDecode(text);
  } on FormatException {
    throw const SettingsImportException(
      'Not a Quicklog settings file: the file is not valid JSON.',
    );
  }
  if (doc is! Map) {
    throw const SettingsImportException(
      'Not a Quicklog settings file: expected a JSON object.',
    );
  }
  final app = doc['app'];
  if (app != kSettingsAppId) {
    throw SettingsImportException(
      app is String
          ? 'This settings file belongs to "$app", not Quicklog.'
          : 'Not a Quicklog settings file: no app id.',
    );
  }
  if (doc['format'] != kSettingsFormat) {
    throw const SettingsImportException(
      'Not a Quicklog settings file: unknown format.',
    );
  }
  final version = doc['formatVersion'];
  if (version is! int || version < 1) {
    throw const SettingsImportException(
      'Invalid settings file: missing or bad format version.',
    );
  }
  if (version > kSettingsFormatVersion) {
    throw SettingsImportException(
      'This settings file uses format version $version, but this Quicklog '
      'only reads up to version $kSettingsFormatVersion. Update Quicklog and '
      'try again.',
    );
  }
  final settings = doc['settings'];
  if (settings is! Map) {
    throw const SettingsImportException(
      'Invalid settings file: no "settings" object.',
    );
  }
  final exportedAt = doc['exportedAt'];
  return SettingsBackup(
    settings: QuicklogSettings.fromJson(Map<String, Object?>.from(settings)),
    formatVersion: version,
    exportedAt: exportedAt is String ? DateTime.tryParse(exportedAt) : null,
  );
}

/// Reads the current settings out of storage and writes imported ones back.
class SettingsBackupService {
  SettingsBackupService({
    PreferencesService? preferences,
    S3SessionController? session,
    DateTime Function()? clock,
  }) : _prefs = preferences ?? PreferencesService(),
       _session = session ?? S3SessionController.instance,
       _clock = clock ?? DateTime.now;

  final PreferencesService _prefs;
  final S3SessionController _session;
  final DateTime Function() _clock;

  /// Transferable settings, with the directory left as '' when defaulted or
  /// when a scoped folder is selected (the grant must be selected again).
  ///
  /// Saving Preferences stores whatever the Directory field shows, so an
  /// untouched default ends up stored as its resolved path. That path is
  /// exported as '' too, so a restore on another machine or install resolves
  /// its own default instead of pinning this one.
  Future<QuicklogSettings> collect() async {
    final s3 = await _prefs.s3Config();
    final scoped = await _prefs.scopedFolder();
    var directory = scoped == null ? await _prefs.storedDirectory() ?? '' : '';
    if (directory.isNotEmpty && directory == await defaultLogDirectory()) {
      directory = '';
    }
    return QuicklogSettings(
      directory: directory,
      scopedFolderNeedsSelection: scoped == null ? null : true,
      autoLogSharedText: await _prefs.autoLogSharedText(),
      storageMode: await _prefs.storageMode(),
      s3RetryTimes: (await _prefs.s3RetrySchedule()).times,
      s3RetryInBackground: await _prefs.s3RetryInBackground(),
      s3Endpoint: s3.endpoint,
      s3Region: s3.region,
      s3Bucket: s3.bucket,
      s3AccessKeyId: s3.accessKeyId,
      s3SecretAccessKey: s3.secretAccessKey,
    );
  }

  Future<String> exportJson() async =>
      encodeSettingsBackup(await collect(), exportedAt: _clock());

  /// Writes every setting present in [settings]; absent ones keep their value.
  ///
  /// The storage mode goes through the session controller, like Save in
  /// Preferences, so the running app switches backends immediately.
  ///
  /// Like Save, refuses S3 settings no client can be built from (e.g. an
  /// invalid endpoint) when the resulting storage mode uses S3: throws
  /// [SettingsImportException] before anything is written.
  ///
  /// Rescheduling the S3 retry job is a best-effort last step: by then every
  /// setting is written, so a WorkManager error there must not read as a
  /// failed import (the caller would keep showing, and later save, the old
  /// values). That error is returned instead of thrown; null means the
  /// schedule is current. Saving in Preferences refreshes it again.
  Future<Object?> apply(QuicklogSettings settings) async {
    // Validate programmatically constructed settings before writing any field.
    final retrySchedule = settings.s3RetryTimes == null
        ? null
        : S3RetrySchedule.parse(settings.s3RetryTimes!);
    final current = await _prefs.s3Config();
    final s3 = S3Config(
      endpoint: settings.s3Endpoint ?? current.endpoint,
      region: settings.s3Region ?? current.region,
      bucket: settings.s3Bucket ?? current.bucket,
      accessKeyId: settings.s3AccessKeyId ?? current.accessKeyId,
      secretAccessKey: settings.s3SecretAccessKey ?? current.secretAccessKey,
    );
    final mode = settings.storageMode ?? await _prefs.storageMode();
    final problem = MinioS3ObjectClient.settingsError(
      s3,
      usesS3: mode.writesToS3,
    );
    if (problem != null) {
      throw SettingsImportException('Invalid S3 settings: $problem');
    }

    final dir = settings.scopedFolderNeedsSelection == true
        ? ''
        : settings.directory;
    // A URI string cannot transfer its Android grant. Even importing back
    // into this install must never silently retain a different active tree.
    if (dir != null || settings.scopedFolderNeedsSelection == true) {
      await _prefs.clearScopedFolder();
    }
    if (dir != null) {
      if (dir.trim().isEmpty) {
        await _prefs.clearDirectory();
      } else {
        await _prefs.setDirectory(dir);
      }
    }
    final autoLog = settings.autoLogSharedText;
    if (autoLog != null) await _prefs.setAutoLogSharedText(autoLog);

    await _prefs.setS3Config(s3);
    if (retrySchedule != null) await _prefs.setS3RetrySchedule(retrySchedule);
    final retryInBackground = settings.s3RetryInBackground;
    if (retryInBackground != null) {
      await _prefs.setS3RetryInBackground(retryInBackground);
    }

    final importedMode = settings.storageMode;
    if (importedMode != null) await _session.setPreferredMode(importedMode);
    try {
      await S3RetryScheduler.current?.refresh(replace: true);
      return null;
    } catch (e) {
      return e;
    }
  }

  /// Validates [text] and applies it. Nothing is written when validation
  /// fails, so a bad file never leaves settings half-imported. A retry
  /// schedule refresh error after a complete write is ignored here; see
  /// [apply] for callers that want to report it.
  Future<SettingsBackup> importJson(String text) async {
    final backup = decodeSettingsBackup(text);
    await apply(backup.settings);
    return backup;
  }
}
