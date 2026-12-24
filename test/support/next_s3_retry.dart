import 'dart:io';

import 'package:quicklog/services/s3_retry_schedule.dart';

/// Prints the next retry after each local time: `<HH:mm,HH:mm> <now>...`.
///
/// A program of its own because Dart takes its time zone from the process, so
/// a test can only choose one (through TZ) for a child.
void main(List<String> args) {
  final schedule = S3RetrySchedule.parse(args.first.split(','));
  for (final now in args.skip(1)) {
    stdout.writeln(schedule.nextAfter(DateTime.parse(now)));
  }
}
