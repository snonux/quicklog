import 'package:flutter_test/flutter_test.dart';
import 'package:quicklog/services/dual_write_s3_repair.dart';
import 'package:quicklog/services/preferences.dart';
import 'package:quicklog/services/s3_upload_receipts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_atomic_s3_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = 'ql-261001-090000.md';
  const second = 'ql-261001-090001.md';
  late PreferencesService ui;
  late PreferencesService worker;

  setUp(() {
    SharedPreferences.setMockInitialValues({'flutter.Directory': '/notes'});
    // Two services over one native store, like the UI and WorkManager
    // engines. The fake is shared with the S3 suites' atomic runs.
    ui = PreferencesService(
      atomicStateChannel: atomicS3StateChannel,
      useAtomicS3State: true,
    );
    worker = PreferencesService(
      atomicStateChannel: atomicS3StateChannel,
      useAtomicS3State: true,
    );
    installFakeAtomicS3State();
  });
  tearDown(removeFakeAtomicS3State);

  test(
    'separate repair services merge and reject stale same-ID clears',
    () async {
      final uiRepairs = DualWriteS3Repair(preferences: ui);
      final workerRepairs = DualWriteS3Repair(preferences: worker);
      await uiRepairs.enqueueUpload(first);
      final captured = await worker.repairRevision('/notes', first);
      await workerRepairs.enqueueUpload(second);
      await uiRepairs.enqueueUpload(first);
      await workerRepairs.clear(
        first,
        folderKey: '/notes',
        expectedRevision: captured,
        checkRevision: true,
      );
      expect(await ui.dualWritePendingUploads(), [first, second]);
      final latest = await worker.repairRevision('/notes', first);
      await workerRepairs.clear(
        first,
        folderKey: '/notes',
        expectedRevision: latest,
        checkRevision: true,
      );
      expect(await ui.dualWritePendingUploads(), [second]);
      await uiRepairs.enqueueDelete(second);
      expect(await worker.dualWritePendingUploads(), isEmpty);
      expect(await worker.dualWritePendingDeletes(), [second]);
      expect(() => ui.setDualWritePendingFolders({}), throwsStateError);
    },
  );

  test(
    'separate receipt services confirm exact payload and refresh cache',
    () async {
      await S3UploadReceipts(
        preferences: ui,
      ).confirm('scope', first, 'old payload');
      await S3UploadReceipts(
        preferences: worker,
      ).confirm('scope', second, 'new');
      expect(await ui.s3UploadReceipts(), {
        'scope': {
          first: S3UploadReceipts.digest('old payload'),
          second: S3UploadReceipts.digest('new'),
        },
      });
    },
  );
  test(
    'native prune receives IDs and refreshes separate engine caches',
    () async {
      final uiReceipts = S3UploadReceipts(preferences: ui);
      final workerReceipts = S3UploadReceipts(preferences: worker);
      await uiReceipts.confirm('scope', first, 'kept');
      await workerReceipts.confirm('scope', second, 'gone');
      await uiReceipts.confirm('other', second, 'other');
      await workerReceipts.prune('scope', {first});
      expect(await worker.s3UploadReceipts(), {
        'scope': {first: S3UploadReceipts.digest('kept')},
        'other': {second: S3UploadReceipts.digest('other')},
      });
      await uiReceipts.confirm('scope', second, 'new');
      expect((await ui.s3UploadReceipts())['scope']!.keys, [first, second]);
      await uiReceipts.prune('scope', {});
      expect((await ui.s3UploadReceipts()).keys, ['other']);
    },
  );
}
