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
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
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
    String sid = 'local_mic_track_sid',
  }) {
    final lp = room.localParticipant!;
    final pub = LocalTrackPublication<LocalAudioTrack>(
      participant: lp,
      info: lk_models.TrackInfo(
        sid: sid,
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

  E2EEManager createManager() => E2EEManager(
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

  // the server ends the session
  void serverDisconnects(E2EContainer container) => container.wsConnector.onData(
    lk_rtc.SignalResponse(
      leave: lk_rtc.LeaveRequest(
        action: lk_rtc.LeaveRequest_Action.DISCONNECT,
        reason: lk_models.DisconnectReason.SERVER_SHUTDOWN,
      ),
    ).writeToBuffer(),
  );

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      methodChannel,
      (call) async => call.method == 'createDataPacketCryptor' ? {'dataCryptorId': 'data-cryptor'} : null,
    );

    container = E2EContainer();
    room = container.room;
    await container.connectRoom();

    factory = _FakeFrameCryptorFactory();
    manager = createManager();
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

  test('a publication taken out of the participant during setup gets no result', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    factory.gate = Completer<void>();

    emitPublished();
    await settle();
    // removePublishedTrack() takes it out of the map first, and emits
    // LocalTrackUnpublishedEvent only once the track has stopped
    room.localParticipant!.trackPublications.remove(publication.sid);
    factory.gate!.complete();
    await settle();

    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty);
    expect(cryptor.disposeCount, 1);

    emitUnpublished();
    await settle();
    expect(cryptor.disposeCount, 1);
  });

  test('a publication taken out of the participant reports nothing more', () async {
    final cryptor = factory.next = _FakeFrameCryptor();

    emitPublished();
    await settle();
    room.localParticipant!.trackPublications.remove(publication.sid);
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();

    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty);
  });

  test('unpublish releases the encryptor even when disabling it fails', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..disableError = StateError('disable failed');

    emitPublished();
    await settle();
    emitUnpublished();
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(manager.localTrackE2EEResult(publication), isNull);
  });

  test('unpublish during setup releases the encryptor even when disabling it fails', () async {
    final cryptor = factory.next = _FakeFrameCryptor()
      ..enableGate = Completer<void>()
      ..disableError = StateError('disable failed');

    emitPublished();
    await settle();
    emitUnpublished();
    await settle();
    cryptor.enableGate!.complete();
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty);
  });

  test('setup with another room releases each encryptor once', () async {
    final cryptor = factory.next = _FakeFrameCryptor()
      ..setKeyIndexGate = Completer<void>()
      ..setKeyIndexError = StateError('setKeyIndex failed')
      ..disposeGate = Completer<void>();

    emitPublished();
    await settle();
    final other = E2EContainer();
    addTearDown(other.dispose);
    final switching = manager.setup(other.room);
    await settle();
    // the setup fails while the encryptor is being disposed
    cryptor.setKeyIndexGate!.complete();
    await settle();
    cryptor.disposeGate!.complete();
    await switching;
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(manager.localTrackE2EEResult(publication), isNull);
  });

  test('publishing again without an unpublish releases the previous result', () async {
    final oldCryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();
    expect(manager.localTrackE2EEResult(publication)?.state, E2EEState.kOk);
    final oldPublication = publication;

    // a full reconnect: rePublishAllTracks() clears the publications and
    // publishes the track again on a new sender, without unpublishing it
    room.localParticipant!.trackPublications.clear();
    final newSender = _FakeSender();
    track.transceiver = _FakeTransceiver(newSender);
    publication = addPublication(sid: 'local_mic_track_sid_2');
    final newCryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();

    expect(manager.localTrackE2EEResult(oldPublication), isNull);
    expect(oldCryptor.disposeCount, 1);
    final result = manager.localTrackE2EEResult(publication);
    expect(identical(result?.sender, newSender), isTrue);
    expect(result?.state, E2EEState.kOk);
    expect(newCryptor.disposeCount, 0);
  });

  test('a publication gone after a reconnect releases its encryptor', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();

    // publishing it again failed, the reconnect completed all the same
    room.localParticipant!.trackPublications.clear();
    room.events.emit(const RoomReconnectedEvent());
    await settle();

    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(cryptor.disposeCount, 1);
  });

  test('a republication that fails leaves no encryptor behind, the room closing releases nothing twice', () async {
    // the room's own listeners run here: the failed republication is reported
    // as an error nobody handled
    final uncaught = <Object>[];
    late E2EContainer restarting;
    runZonedGuarded(() => restarting = E2EContainer(), (error, _) => uncaught.add(error));
    addTearDown(() => restarting.dispose());
    await restarting.connectRoom();
    final restartingManager = createManager();
    await restartingManager.setup(restarting.room);

    final participant = restarting.room.localParticipant!;
    final failingTrack = _FailingCaptureAudioTrack(_FakeMediaStream('mic-stream'), _FakeMediaStreamTrack());
    failingTrack.transceiver = _FakeTransceiver(_FakeSender());
    final failingPublication = LocalTrackPublication<LocalAudioTrack>(
      participant: participant,
      info: lk_models.TrackInfo(
        sid: 'local_mic_track_sid',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
        encryption: lk_models.Encryption_Type.GCM,
      ),
      track: failingTrack,
    );
    participant.addTrackPublication(failingPublication);
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    [participant.events, restarting.room.events].emit(
      LocalTrackPublishedEvent(participant: participant, publication: failingPublication),
    );
    await settle();
    expect(restartingManager.localTrackE2EEResult(failingPublication)?.state, E2EEState.kOk);

    // a full reconnect re-joins and publishes the track again, which fails
    final handlers = restarting.wsConnector.handlers;
    restarting.engine.fullReconnectOnNext = true;
    restarting.wsConnector.onDispose();
    for (var i = 0; i < 200 && identical(restarting.wsConnector.handlers, handlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await restarting.answerJoin();
    for (var i = 0; i < 200 && uncaught.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await settle();
    expect(uncaught, contains(isA<StateError>()), reason: 'the republication failed');
    expect(participant.trackPublications, isEmpty);
    expect(cryptor.disposeCount, 1, reason: 'the encryptor of the replaced sender is released');

    serverDisconnects(restarting);
    await restarting.room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(restartingManager.localTrackE2EEResult(failingPublication), isNull);
  });

  test('the room closing releases every encryptor, whatever the publications', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();
    // the publication left the participant without any event
    room.localParticipant!.trackPublications.clear();

    serverDisconnects(container);
    await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await settle();

    expect(cryptor.disposeCount, 1);
    expect(manager.localTrackE2EEResult(publication), isNull);
  });

  test('disposing the room releases every encryptor, whatever the publications', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();
    room.localParticipant!.trackPublications.clear();

    await room.dispose();
    await settle();

    expect(cryptor.disposeCount, 1);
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
  Object? disableError;
  Completer<void>? setKeyIndexGate;
  Object? setKeyIndexError;
  Completer<void>? disposeGate;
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
    final disableError = this.disableError;
    if (!enabled && disableError != null) throw disableError;
    isEnabled = enabled;
    // the native side may report as soon as the encryptor is enabled
    if (enabled && reportOkOnEnable) report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await enableGate?.future;
    return true;
  }

  @override
  Future<bool> setKeyIndex(int index) async {
    await setKeyIndexGate?.future;
    final error = setKeyIndexError;
    if (error != null) throw error;
    return true;
  }

  @override
  Future<void> updateCodec(String codec) async {}

  @override
  Future<void> dispose() async {
    disposeCount++;
    await disposeGate?.future;
  }
}

class _FailingCaptureAudioTrack extends LocalAudioTrack {
  _FailingCaptureAudioTrack(rtc.MediaStream stream, rtc.MediaStreamTrack mediaTrack)
    : super(TrackSource.microphone, stream, mediaTrack, const AudioCaptureOptions());

  @override
  Future<void> startCapture() async => throw StateError('capture failed');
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
