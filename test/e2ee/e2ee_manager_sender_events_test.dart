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

// TrackE2EEStateEvent of a local publication's encryptor, through the real
// FrameCryptorImpl on mocked platform channels. A state the native side
// reports while the encryptor is being enabled must not be lost; the rest is
// how upstream already behaves.

@Timeout(Duration(seconds: 5))
library;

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

  test('a state reported while the encryptor is enabled is emitted', () async {
    await h.setUp();
    h.channel.stateOnEnable = 'ok';

    h.emitPublished();
    await h.settle();

    expect(h.stateEvents.map((e) => e.state), [E2EEState.kOk]);
    expect(identical(h.stateEvents.single.publication, h.publication), isTrue);
  });

  test('a state reported before setEnabled returns is emitted', () async {
    await h.setUp();
    // the report is delivered while setEnabled(true) is still running, so only
    // a callback attached before setEnabled sees it
    h.channel
      ..stateOnEnable = 'ok'
      ..enableLatency = const Duration(milliseconds: 20);

    h.emitPublished();
    await h.settle();

    expect(h.stateEvents.map((e) => e.state), [E2EEState.kOk]);
  });

  test('states reported after setup are emitted', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();
    expect(h.stateEvents, isEmpty);

    h.channel.report(h.channel.lastCryptorId, 'ok');
    h.channel.report(h.channel.lastCryptorId, 'missingKey');
    await h.settle();

    expect(h.stateEvents.map((e) => e.state), [E2EEState.kOk, E2EEState.kMissingKey]);
  });

  test('unpublish disables and disposes the encryptor', () async {
    await h.setUp();

    h.emitPublished();
    await h.settle();
    final id = h.channel.lastCryptorId;
    expect(h.channel.enabledCalls(id), [true]);

    h.emitUnpublished();
    await h.settle();

    expect(h.channel.enabledCalls(id), [true, false]);
    expect(h.channel.disposeCount(id), 1);
  });

  test('a publication without encryption gets no encryptor', () async {
    await h.setUp(encryption: lk_models.Encryption_Type.NONE);

    h.emitPublished();
    await h.settle();

    expect(h.channel.createCount, 0);
    expect(h.stateEvents, isEmpty);
  });
}
