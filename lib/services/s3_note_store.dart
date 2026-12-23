import 'dart:convert';

import 'log_service.dart';
import 's3_object_client.dart';
import 's3_operation_lease.dart';

/// The bucket returned an object, but its bytes are not UTF-8 text. Still a
/// [FormatException] for existing callers; a type of its own because the S3
/// client throws plain ones for error pages it cannot parse, and those mean
/// the bucket was never reached, not that the object is unreadable.
class S3ObjectNotTextError implements FormatException {
  const S3ObjectNotTextError(this.id, this.message);

  final String id;

  @override
  final String message;

  @override
  Object? get source => null;

  @override
  int? get offset => null;

  @override
  String toString() => 'S3 object $id is not UTF-8 text: $message';
}

/// S3-backed [NoteStore]: object keys are `ql-YYMMDD-HHmmss.md` (same contract
/// as [LocalNoteStore]). Edit overwrites the same key.
class S3NoteStore implements NoteStore {
  S3NoteStore(this.client, {Future<void> Function()? onFailure})
    : _onFailure = onFailure;

  final S3ObjectClient client;
  final Future<void> Function()? _onFailure;

  /// Degrade on real transport / S3 service failures — not bad ids
  /// ([ArgumentError]). Missing-object ([isMissingObjectError]) is skipped only
  /// when [allowMissingObject] is true (read path).
  bool _shouldMarkFailure(Object error, {required bool allowMissingObject}) {
    if (error is ArgumentError || error is S3OperationBusy) return false;
    if (allowMissingObject && isMissingObjectError(error)) return false;
    return true;
  }

  Future<T> _guard<T>(
    Future<T> Function() op, {
    bool allowMissingObject = false,
  }) async {
    try {
      return await op();
    } catch (e) {
      if (_shouldMarkFailure(e, allowMissingObject: allowMissingObject)) {
        final hook = _onFailure;
        if (hook != null) {
          try {
            await hook();
          } catch (_) {
            // Degrade hook must not mask the original I/O error.
          }
        }
      }
      rethrow;
    }
  }

  void _requireId(String id) {
    if (parseLogEntryId(id) == null) {
      throw ArgumentError.value(id, 'id', 'must match ql-YYMMDD-HHmmss.md');
    }
  }

  @override
  Future<LogEntry> create(String text, {DateTime? now}) {
    return _guard(() async {
      final stamp = now ?? DateTime.now();
      final id = logEntryIdFor(stamp);
      await client.putObject(id, utf8.encode(text));
      return LogEntry(id: id, timestamp: parseLogEntryId(id)!);
    });
  }

  @override
  Future<List<LogEntry>> list() {
    return _guard(() async {
      final keys = await client.listKeys(prefix: 'ql-');
      final entries = <LogEntry>[];
      for (final key in keys) {
        final ts = parseLogEntryId(key);
        if (ts == null) continue;
        entries.add(LogEntry(id: key, timestamp: ts));
      }
      entries.sort((a, b) => b.timestamp.compareTo(a.timestamp));
      return entries;
    });
  }

  @override
  Future<String> read(String id) {
    return _guard(() async {
      _requireId(id);
      final bytes = await client.getObject(id);
      try {
        return utf8.decode(bytes);
      } on FormatException catch (error) {
        throw S3ObjectNotTextError(id, error.message);
      }
    }, allowMissingObject: true);
  }

  @override
  Future<void> update(String id, String text) {
    return _guard(() async {
      _requireId(id);
      await client.putObject(id, utf8.encode(text));
    });
  }

  @override
  Future<void> delete(String id) {
    return _guard(() async {
      _requireId(id);
      await client.deleteObject(id);
    });
  }

  @override
  Future<String> firstLine(String id) async {
    // Preview helper: never degrade the session. Missing keys, bad ids, and
    // even transport errors here only yield an empty subtitle.
    try {
      if (parseLogEntryId(id) == null) return '';
      // A ranged GET: the subtitle is one ellipsised line, so the head of
      // the object is enough even when the first line is longer than it.
      final bytes = await client.getObjectPrefix(id, firstLinePrefixBytes);
      return firstLineOf(_decodePrefix(bytes));
    } catch (_) {
      return '';
    }
  }

  @override
  Future<String> preview(String id, {int maxChars = 200}) async {
    return previewOf(await read(id), maxChars: maxChars);
  }

  /// How much of an object [firstLine] downloads.
  static const int firstLinePrefixBytes = 4096;

  /// UTF-8 text of an object's head. A multi-byte character cut by the byte
  /// range is dropped rather than reported as malformed; malformed bytes
  /// before it still throw, as a full decode would.
  static String _decodePrefix(List<int> bytes) {
    final out = StringBuffer();
    final sink = const Utf8Decoder().startChunkedConversion(
      StringConversionSink.fromStringSink(out),
    );
    // Not closed on purpose: close() would report the cut character.
    sink.add(bytes);
    return out.toString();
  }

  /// Cheap connectivity check for [S3SessionController.retryS3].
  Future<void> probe() => _guard(() => client.listKeys(prefix: 'ql-'));
}
