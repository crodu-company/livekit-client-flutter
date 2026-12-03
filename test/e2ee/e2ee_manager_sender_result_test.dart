// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// E2EEManager.localTrackE2EEResult: the last state of a local publication's
// encryptor, readable regardless of when the app starts listening, and gone
// once the publication's encryptor is released.

@Timeout(Duration(seconds: 5))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../mock/frame_cryptor_channel_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SenderE2EEHarness h;

  setUp(() {
    h = SenderE2EEHarness();
  });

  tearDown(() => h.tearDown());

  test('a state reported while the encryptor is enabled is readable afterwards', () async {
    await h.setUp();
    h.channel
      ..stateOnEnable = 'ok'
      ..enableLatency = const Duration(milliseconds: 20);

    h.emitPublished();
    await h.settle();

    final result = h.manager.localTrackE2EEResult(h.publication);
    expect(result, isNotNull);
    expect(result!.state, E2EEState.kOk);
    expect(result.error, isNull);
  });

  test('a publication whose encryptor has not reported has an empty result', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();

    final result = h.manager.localTrackE2EEResult(h.publication);
    expect(result, isNotNull);
    expect(result!.state, isNull);
    expect(result.error, isNull);
  });

  test('later states replace the result', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();
    h.channel.report(h.channel.lastCryptorId, 'ok');
    h.channel.report(h.channel.lastCryptorId, 'missingKey');
    await h.settle();

    expect(h.manager.localTrackE2EEResult(h.publication)?.state, E2EEState.kMissingKey);
  });

  test('the result is removed on unpublish', () async {
    await h.setUp();
    h.channel.stateOnEnable = 'ok';

    h.emitPublished();
    await h.settle();
    expect(h.manager.localTrackE2EEResult(h.publication)?.state, E2EEState.kOk);

    h.emitUnpublished();
    await h.settle();

    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });

  test('unpublish while the encryptor is created leaves no result behind', () async {
    await h.setUp();
    h.channel
      ..stateOnEnable = 'ok'
      ..createGate = Completer<void>();

    h.emitPublished();
    await h.settle();
    h.emitUnpublished();
    await h.settle();
    h.channel.createGate!.complete();
    await h.settle();
    h.channel.report(h.channel.lastCryptorId, 'ok');
    await h.settle();

    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });

  test('no state event for a publication withdrawn while its encryptor is created', () async {
    await h.setUp();
    h.channel
      ..stateOnEnable = 'ok'
      ..createGate = Completer<void>();

    h.emitPublished();
    await h.settle();
    h.emitUnpublished();
    await h.settle();
    h.channel.createGate!.complete();
    await h.settle();
    h.channel.report(h.channel.lastCryptorId, 'ok');
    await h.settle();

    expect(h.stateEvents, isEmpty);
  });

  test('no state event while a withdrawn encryptor is being released', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();
    // the native side reports while setEnabled(false) runs, before dispose()
    h.channel.stateOnDisable = 'ok';
    h.emitUnpublished();
    await h.settle();

    expect(h.channel.disposeCount(h.channel.lastCryptorId), 1);
    expect(h.stateEvents, isEmpty);
  });

  test('no state event after the manager moves to another room mid-setup', () async {
    await h.setUp();
    h.channel
      ..stateOnEnable = 'ok'
      ..createGate = Completer<void>();

    h.emitPublished();
    await h.settle();
    final other = Room();
    await h.manager.setup(other);
    h.channel.createGate!.complete();
    await h.settle();
    h.channel.report(h.channel.lastCryptorId, 'ok');
    await h.settle();
    await other.dispose();

    expect(h.stateEvents, isEmpty);
    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });

  test('a replaced encryptor of the same publication no longer reports', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();
    final first = h.channel.lastCryptorId;
    h.emitPublished();
    await h.settle();
    final second = h.channel.lastCryptorId;
    expect(second, isNot(first));

    h.channel.report(first, 'missingKey');
    await h.settle();
    expect(h.stateEvents, isEmpty);
    expect(h.manager.localTrackE2EEResult(h.publication)?.state, isNull);

    h.channel.report(second, 'ok');
    await h.settle();
    expect(h.stateEvents.map((e) => e.state), [E2EEState.kOk]);
    expect(h.manager.localTrackE2EEResult(h.publication)?.state, E2EEState.kOk);
  });

  test('a failure to create the encryptor is recorded', () async {
    // the manager's listeners run in the zone they were set up in
    final errors = <Object>[];
    await runZonedGuarded(h.setUp, (error, _) => errors.add(error));
    h.channel.failCreate = true;

    h.emitPublished();
    await h.settle();

    // the failure still surfaces as it does upstream
    expect(errors, hasLength(1));
    final result = h.manager.localTrackE2EEResult(h.publication);
    expect(result, isNotNull);
    expect(result!.state, isNull);
    expect(result.error, isNotNull);

    h.emitUnpublished();
    await h.settle();
    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });

  test('the results are cleared when the manager moves to another room', () async {
    await h.setUp();
    h.channel.stateOnEnable = 'ok';

    h.emitPublished();
    await h.settle();
    expect(h.manager.localTrackE2EEResult(h.publication), isNotNull);

    final other = Room();
    await h.manager.setup(other);
    await other.dispose();

    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });

  test('a publication without encryption has no result', () async {
    await h.setUp(encryption: lk_models.Encryption_Type.NONE);

    h.emitPublished();
    await h.settle();

    expect(h.manager.localTrackE2EEResult(h.publication), isNull);
  });
}
