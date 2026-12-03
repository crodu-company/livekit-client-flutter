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

// The encryptor of a local publication: its state is kept per publication and
// sender, so it can be read regardless of when the app starts listening, and a
// publication withdrawn while its encryptor is being set up leaves nothing
// behind.

// ignore_for_file: invalid_use_of_internal_member

@Timeout(Duration(seconds: 5))
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/extensions.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel('FlutterWebRTC.Method');

  late E2EContainer container;
  late Room room;
  late _FakeFrameCryptorFactory factory;
  late E2EEManager manager;
  late _FakeSender sender;
  late LocalAudioTrack track;
  late LocalTrackPublication<LocalAudioTrack> publication;
  final stateEvents = <TrackE2EEStateEvent>[];

  LocalTrackPublication<LocalAudioTrack> addPublication({
    lk_models.Encryption_Type encryption = lk_models.Encryption_Type.GCM,
  }) {
    final lp = room.localParticipant!;
    final pub = LocalTrackPublication<LocalAudioTrack>(
      participant: lp,
      info: lk_models.TrackInfo(
        sid: 'local_mic_track_sid',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
        encryption: encryption,
      ),
      track: track,
    );
    lp.addTrackPublication(pub);
    return pub;
  }

  void emitPublished() {
    final lp = room.localParticipant!;
    [lp.events, room.events].emit(LocalTrackPublishedEvent(participant: lp, publication: publication));
  }

  void emitUnpublished() {
    final lp = room.localParticipant!;
    [lp.events, room.events].emit(LocalTrackUnpublishedEvent(participant: lp, publication: publication));
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      methodChannel,
      (call) async => call.method == 'createDataPacketCryptor' ? {'dataCryptorId': 'data-cryptor'} : null,
    );

    container = E2EContainer();
    room = container.room;
    await container.connectRoom();

    factory = _FakeFrameCryptorFactory();
    manager = E2EEManager(
      BaseKeyProvider(
        TestKeyProvider(),
        rtc.KeyProviderOptions(
          sharedKey: true,
          ratchetSalt: Uint8List(16),
          ratchetWindowSize: 16,
          keyRingSize: 1,
          failureTolerance: -1,
          discardFrameWhenCryptorNotReady: false,
        ),
      ),
      cryptorFactory: factory,
    );
    await manager.setup(room);

    sender = _FakeSender();
    track = LocalAudioTrack(
      TrackSource.microphone,
      _FakeMediaStream('mic-stream'),
      _FakeMediaStreamTrack(),
      const AudioCaptureOptions(),
    );
    track.transceiver = _FakeTransceiver(sender);
    publication = addPublication();

    stateEvents.clear();
    room.events.listen((event) {
      if (event is TrackE2EEStateEvent) stateEvents.add(event);
    });
  });

  tearDown(() async {
    await container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, null);
  });

  test('a state reported during setup is readable afterwards', () async {
    factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;

    emitPublished();
    await settle();

    final result = manager.localTrackE2EEResult(publication);
    expect(result, isNotNull);
    expect(identical(result!.publication, publication), isTrue);
    expect(identical(result.sender, sender), isTrue);
    expect(result.state, E2EEState.kOk);
    expect(result.error, isNull);
    expect(stateEvents.map((e) => e.state), [E2EEState.kOk]);
    expect(identical(stateEvents.single.publication, publication), isTrue);
  });

  test('the callback is attached before the encryptor is enabled', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;

    emitPublished();
    await settle();

    expect(cryptor.callbackSetBeforeEnable, isTrue);
    expect(manager.localTrackE2EEResult(publication)?.state, E2EEState.kOk);
  });

  test('the result is bound to the sender read when setup started', () async {
    factory.gate = Completer<void>();

    emitPublished();
    await settle();
    // the track moves to another sender while the factory runs
    track.transceiver = _FakeTransceiver(_FakeSender());
    factory.gate!.complete();
    await settle();

    expect(factory.senders, hasLength(1));
    expect(identical(factory.senders.single, sender), isTrue);
    expect(identical(manager.localTrackE2EEResult(publication)?.sender, sender), isTrue);
  });

  test('later states update the result and are emitted', () async {
    final cryptor = factory.next = _FakeFrameCryptor();

    emitPublished();
    await settle();
    expect(manager.localTrackE2EEResult(publication)?.state, isNull);
    expect(stateEvents, isEmpty);

    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateMissingKey);
    await settle();

    expect(manager.localTrackE2EEResult(publication)?.state, E2EEState.kMissingKey);
    expect(stateEvents.map((e) => e.state), [E2EEState.kOk, E2EEState.kMissingKey]);
  });

  test('unpublish while the factory runs releases the encryptor', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    factory.gate = Completer<void>();

    emitPublished();
    await settle();
    emitUnpublished();
    await settle();
    factory.gate!.complete();
    await settle();
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(cryptor.isEnabled, isFalse);
    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty);
  });

  test('unpublish while the encryptor is being enabled releases it', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..enableGate = Completer<void>();

    emitPublished();
    await settle();
    emitUnpublished();
    await settle();
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    cryptor.enableGate!.complete();
    await settle();
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty);
  });

  test('a failure after the factory releases the encryptor and leaves nothing', () async {
    final cryptor = factory.next = _FakeFrameCryptor()
      ..reportOkOnEnable = true
      ..setKeyIndexError = StateError('setKeyIndex failed');

    emitPublished();
    await settle();
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(cryptor.isEnabled, isFalse);
    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty, reason: 'an ok reported during the failed setup must not be emitted');
  });

  test('a factory failure is recorded until the publication is withdrawn', () async {
    factory.error = StateError('no encryptor');

    emitPublished();
    await settle();

    final result = manager.localTrackE2EEResult(publication);
    expect(result, isNotNull);
    expect(result!.state, isNull);
    expect(result.error, isA<StateError>());
    expect(stateEvents, isEmpty);

    emitUnpublished();
    await settle();
    expect(manager.localTrackE2EEResult(publication), isNull);
  });

  test('a publication without encryption has no result', () async {
    room.localParticipant!.trackPublications.clear();
    publication = addPublication(encryption: lk_models.Encryption_Type.NONE);

    emitPublished();
    await settle();

    expect(factory.senders, isEmpty);
    expect(manager.localTrackE2EEResult(publication), isNull);
  });
}

class _FakeFrameCryptorFactory extends Fake implements rtc.FrameCryptorFactory {
  final senders = <rtc.RTCRtpSender>[];
  _FakeFrameCryptor? next;
  Completer<void>? gate;
  Object? error;

  @override
  Future<rtc.FrameCryptor> createFrameCryptorForRtpSender({
    required String participantId,
    required rtc.RTCRtpSender sender,
    required rtc.Algorithm algorithm,
    required rtc.KeyProvider keyProvider,
  }) async {
    senders.add(sender);
    await gate?.future;
    final error = this.error;
    if (error != null) throw error;
    return next ?? _FakeFrameCryptor();
  }
}

class _FakeFrameCryptor extends Fake implements rtc.FrameCryptor {
  @override
  Function(String participantId, rtc.FrameCryptorState state)? onFrameCryptorStateChanged;

  bool reportOkOnEnable = false;
  Completer<void>? enableGate;
  Object? setKeyIndexError;
  bool isEnabled = false;
  bool? callbackSetBeforeEnable;
  int disposeCount = 0;

  @override
  String get participantId => 'local';

  void report(rtc.FrameCryptorState state) => onFrameCryptorStateChanged?.call(participantId, state);

  @override
  Future<bool> setEnabled(bool enabled) async {
    if (enabled) {
      callbackSetBeforeEnable ??= onFrameCryptorStateChanged != null;
    }
    isEnabled = enabled;
    // the native side may report as soon as the encryptor is enabled
    if (enabled && reportOkOnEnable) report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await enableGate?.future;
    return true;
  }

  @override
  Future<bool> setKeyIndex(int index) async {
    final error = setKeyIndexError;
    if (error != null) throw error;
    return true;
  }

  @override
  Future<void> updateCodec(String codec) async {}

  @override
  Future<void> dispose() async {
    disposeCount++;
  }
}

class _FakeSender extends Fake implements rtc.RTCRtpSender {}

class _FakeTransceiver extends Fake implements rtc.RTCRtpTransceiver {
  _FakeTransceiver(this.sender);

  @override
  final rtc.RTCRtpSender sender;
}

class _FakeMediaStream extends Fake implements rtc.MediaStream {
  _FakeMediaStream(this.id);

  @override
  final String id;

  @override
  Future<void> dispose() async {}
}

class _FakeMediaStreamTrack extends Fake implements rtc.MediaStreamTrack {
  @override
  rtc.StreamTrackCallback? onEnded;

  @override
  rtc.StreamTrackCallback? onMute;

  @override
  rtc.StreamTrackCallback? onUnMute;

  @override
  bool enabled = true;

  @override
  bool? get muted => false;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}

  @override
  String get id => 'mic-1';

  @override
  String get kind => 'audio';
}
