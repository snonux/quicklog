import 'dart:io';

/// Defaults targeting Garage path-style at garage.f3s.buetow.org.
const String kDefaultS3Endpoint = 'https://garage.f3s.buetow.org';
const String kDefaultS3Region = 'garage';
const String kDefaultS3Bucket = 'quicklog';

/// User-configured S3 connection settings (never logged; secrets on-device only).
class S3Config {
  const S3Config({
    required this.endpoint,
    required this.region,
    required this.bucket,
    required this.accessKeyId,
    required this.secretAccessKey,
  });

  /// Settings as every reader sees them: [endpoint], [region] and [bucket]
  /// are trimmed, and a missing or blank one falls back to its default
  /// ([kDefaultS3Endpoint], [kDefaultS3Region], [kDefaultS3Bucket]). The
  /// credentials are trimmed too (absent means empty), as [fromEnvironment]
  /// trims them: S3 keys never contain edge whitespace, so a trailing space or
  /// newline is a paste artifact (e.g. from quicklog.env) that would otherwise
  /// pass [hasCredentials] yet fail every signed request. Only the edges are
  /// trimmed; inner characters are kept as typed.
  ///
  /// The single place stored preferences, the Preferences form, imported
  /// settings and the drain CLI's environment become an [S3Config]. The
  /// endpoint keeps its scheme as given; [host], [port] and [useSSL] add
  /// `https://` when it has none.
  factory S3Config.fromRaw({
    String? endpoint,
    String? region,
    String? bucket,
    String? accessKeyId,
    String? secretAccessKey,
  }) {
    return S3Config(
      endpoint: _trimmedOr(endpoint, kDefaultS3Endpoint),
      region: _trimmedOr(region, kDefaultS3Region),
      bucket: _trimmedOr(bucket, kDefaultS3Bucket),
      accessKeyId: accessKeyId?.trim() ?? '',
      secretAccessKey: secretAccessKey?.trim() ?? '',
    );
  }

  final String endpoint;
  final String region;
  final String bucket;
  final String accessKeyId;
  final String secretAccessKey;

  /// This config as `PreferencesService.s3Config` reads it back once stored
  /// (see [S3Config.fromRaw]). Validate this, not the raw form input, so a
  /// value that is only blank or space-padded is judged by what will be used.
  S3Config normalized() => S3Config.fromRaw(
    endpoint: endpoint,
    region: region,
    bucket: bucket,
    accessKeyId: accessKeyId,
    secretAccessKey: secretAccessKey,
  );

  bool get hasCredentials =>
      accessKeyId.trim().isNotEmpty && secretAccessKey.trim().isNotEmpty;

  /// Host-only endpoint for the Minio client (no scheme/path).
  String get host {
    final uri = Uri.parse(_normalizeEndpoint(endpoint));
    if (uri.host.isEmpty) {
      throw FormatException('S3 endpoint has no host: $endpoint');
    }
    return uri.host;
  }

  bool get useSSL {
    final uri = Uri.parse(_normalizeEndpoint(endpoint));
    if (uri.scheme == 'http') return false;
    return true;
  }

  int get port {
    final uri = Uri.parse(_normalizeEndpoint(endpoint));
    if (uri.hasPort) return uri.port;
    return useSSL ? 443 : 80;
  }

  static String _normalizeEndpoint(String raw) {
    final trimmed = _trimmedOr(raw, kDefaultS3Endpoint);
    if (trimmed.contains('://')) return trimmed;
    return 'https://$trimmed';
  }

  /// [raw] trimmed, or [fallback] when it is null or blank.
  static String _trimmedOr(String? raw, String fallback) {
    final trimmed = raw?.trim() ?? '';
    return trimmed.isEmpty ? fallback : trimmed;
  }

  /// Builds a config from the standard `GARAGE_*` environment variables as
  /// loaded from `~/.config/garage/quicklog.env` by the laptop-side wrappers
  /// (the quicklog-drain script, taskwarrior::quicklog_import, the E2E
  /// harness). Empty variables fall back to the Garage defaults; missing
  /// credentials keep [hasCredentials] false so callers can report it.
  factory S3Config.fromEnvironment([Map<String, String>? env]) {
    final e = env ?? Platform.environment;

    String value(String name) {
      final raw = e[name] ?? '';
      final trimmed = raw.trim();
      return trimmed.isNotEmpty ? trimmed : _fallbackFor(name);
    }

    return S3Config(
      endpoint: value('GARAGE_ENDPOINT'),
      region: value('GARAGE_REGION'),
      bucket: value('GARAGE_BUCKET'),
      accessKeyId: (e['GARAGE_ACCESS_KEY_ID'] ?? '').trim(),
      secretAccessKey: (e['GARAGE_SECRET_ACCESS_KEY'] ?? '').trim(),
    );
  }

  static String _fallbackFor(String name) {
    return switch (name) {
      'GARAGE_ENDPOINT' => kDefaultS3Endpoint,
      'GARAGE_REGION' => kDefaultS3Region,
      'GARAGE_BUCKET' => kDefaultS3Bucket,
      _ => '',
    };
  }
}
