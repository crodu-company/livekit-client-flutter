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
// behind. An encryptor that was enabled is released only once its track can no
// longer carry media (its sender removed, its peer connection closed), and it
// is never disabled.

// ignore_for_file: invalid_use_of_internal_member

@Timeout(Duration(seconds: 5))
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/transport.dart' show PeerConnectionCreate;
import 'package:livekit_client/src/extensions.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/peerconnection_mock.dart';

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

  test('a failure after the factory leaves nothing, its encryptor goes with its track', () async {
    final cryptor = factory.next = _FakeFrameCryptor()
      ..reportOkOnEnable = true
      ..setKeyIndexError = StateError('setKeyIndex failed');

    emitPublished();
    await settle();
    cryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();

    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(stateEvents, isEmpty, reason: 'an ok reported during the failed setup must not be emitted');
    expect(cryptor.disposeCount, 0, reason: 'the track is still on its sender');
    expect(cryptor.disableCount, 0);
    expect(cryptor.isEnabled, isTrue);

    // unpublished: the sender no longer carries the track
    emitUnpublished();
    await settle();
    expect(cryptor.disposeCount, 1);
    expect(cryptor.disableCount, 0);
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

  test(
    'setup with another room releases the encryptors of the previous one once, after its peer connections',
    () async {
      final cryptor = factory.next = _FakeFrameCryptor()
        ..setKeyIndexGate = Completer<void>()
        ..setKeyIndexError = StateError('setKeyIndex failed')
        ..disposeGate = Completer<void>();

      emitPublished();
      await settle();
      final other = E2EContainer();
      addTearDown(other.dispose);
      await manager.setup(other.room);
      await settle();
      // the setup fails after the switch
      cryptor.setKeyIndexGate!.complete();
      await settle();
      expect(manager.localTrackE2EEResult(publication), isNull);
      expect(cryptor.disposeCount, 0, reason: 'the previous room still has its peer connections');

      serverDisconnects(container);
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();
      cryptor.disposeGate!.complete();
      await settle();

      expect(cryptor.disposeCount, 1);
      expect(cryptor.disableCount, 0);
      expect(manager.localTrackE2EEResult(publication), isNull);
    },
  );

  test('publishing again without an unpublish drops the previous result, its encryptor goes with its track', () async {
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
    expect(oldCryptor.disposeCount, 0, reason: 'the peer connection of its sender is still open here');
    expect(oldCryptor.isEnabled, isTrue);
    final result = manager.localTrackE2EEResult(publication);
    expect(identical(result?.sender, newSender), isTrue);
    expect(result?.state, E2EEState.kOk);
    expect(newCryptor.disposeCount, 0);

    serverDisconnects(container);
    await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await settle();
    expect(oldCryptor.disposeCount, 1);
    expect(oldCryptor.disableCount, 0);
  });

  test('a publication on its way out keeps its encryptor until it is unpublished', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();
    final leaving = publication;

    // removePublishedTrack() takes it out of the participant first, its track
    // stays on the sender until removeTrack(); another publication meanwhile
    room.localParticipant!.trackPublications.remove(leaving.sid);
    publication = addPublication(sid: 'local_mic_track_sid_2');
    factory.next = _FakeFrameCryptor();
    emitPublished();
    await settle();

    expect(manager.localTrackE2EEResult(leaving), isNull);
    expect(cryptor.disposeCount, 0);
    expect(cryptor.disableCount, 0);
    expect(cryptor.isEnabled, isTrue);

    publication = leaving;
    emitUnpublished();
    await settle();
    expect(cryptor.disposeCount, 1);
    expect(cryptor.disableCount, 0);
  });

  test('a publication gone after a reconnect has no result, its encryptor goes with its track', () async {
    final cryptor = factory.next = _FakeFrameCryptor()..reportOkOnEnable = true;
    emitPublished();
    await settle();

    // publishing it again failed, the reconnect completed all the same
    room.localParticipant!.trackPublications.clear();
    room.events.emit(const RoomReconnectedEvent());
    await settle();

    expect(manager.localTrackE2EEResult(publication), isNull);
    expect(cryptor.disposeCount, 0, reason: 'the peer connection of its sender is still open here');

    serverDisconnects(container);
    await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await settle();
    expect(cryptor.disposeCount, 1);
    expect(cryptor.disableCount, 0);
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

  group('peer connections that may still carry media', () {
    final log = <String>[];
    final peerConnections = <_RecordingPeerConnection>[];
    late E2EContainer recorded;
    late E2EEManager recordedManager;
    final uncaught = <Object>[];

    // A room whose peer connections log their close in [log], with the
    // encryptor of a local publication (its capture fails if published again)
    // and of a subscribed remote track, both logging their release in [log].
    Future<(_FakeFrameCryptor sending, _FakeFrameCryptor receiving)> connectRecorded() async {
      log.clear();
      peerConnections.clear();
      uncaught.clear();
      runZonedGuarded(
        () => recorded = E2EContainer(peerConnectionCreate: _RecordingPeerConnection.creator(log, peerConnections)),
        (error, _) => uncaught.add(error),
      );
      addTearDown(() => recorded.dispose());
      await recorded.connectRoom();
      recordedManager = createManager();
      await recordedManager.setup(recorded.room);

      final participant = recorded.room.localParticipant!;
      final localTrack = _FailingCaptureAudioTrack(_FakeMediaStream('mic-stream'), _FakeMediaStreamTrack());
      localTrack.transceiver = _FakeTransceiver(_FakeSender());
      final localPublication = LocalTrackPublication<LocalAudioTrack>(
        participant: participant,
        info: lk_models.TrackInfo(
          sid: 'local_mic_track_sid',
          type: lk_models.TrackType.AUDIO,
          source: lk_models.TrackSource.MICROPHONE,
          encryption: lk_models.Encryption_Type.GCM,
        ),
        track: localTrack,
      );
      participant.addTrackPublication(localPublication);
      final sending = factory.next = _FakeFrameCryptor(name: 'sending encryptor', log: log)..reportOkOnEnable = true;
      [participant.events, recorded.room.events].emit(
        LocalTrackPublishedEvent(participant: participant, publication: localPublication),
      );
      await settle();
      expect(recordedManager.localTrackE2EEResult(localPublication)?.state, E2EEState.kOk);

      await recorded.simulateRemoteParticipantJoin('remote');
      final remote = recorded.room.remoteParticipants['remote']!;
      final remoteTrack = RemoteAudioTrack(
        TrackSource.microphone,
        _FakeMediaStream('remote-stream'),
        _FakeMediaStreamTrack(),
        receiver: _FakeReceiver(),
      );
      final remotePublication = RemoteTrackPublication<RemoteAudioTrack>(
        participant: remote,
        info: lk_models.TrackInfo(
          sid: 'remote_mic_track_sid',
          type: lk_models.TrackType.AUDIO,
          source: lk_models.TrackSource.MICROPHONE,
          mimeType: 'audio/opus',
          encryption: lk_models.Encryption_Type.GCM,
        ),
        track: remoteTrack,
      );
      remote.addTrackPublication(remotePublication);
      final receiving = factory.nextReceiver = _FakeFrameCryptor(name: 'receiving decryptor', log: log);
      [remote.events, recorded.room.events].emit(
        TrackSubscribedEvent(participant: remote, publication: remotePublication, track: remoteTrack),
      );
      await settle();
      expect(receiving.isEnabled, isTrue);
      return (sending, receiving);
    }

    // Every encryptor is released once, never disabled, and only after each of
    // [closing] logged its close.
    void expectReleasedAfterClose(List<_FakeFrameCryptor> cryptors, List<_RecordingPeerConnection> closing) {
      for (final cryptor in cryptors) {
        expect(cryptor.disableCount, 0, reason: '${cryptor.name} is never disabled');
        expect(cryptor.disposeCount, 1, reason: '${cryptor.name} is released once');
      }
      final closes = [for (final pc in closing) log.indexOf('${pc.id} closed')];
      expect(closes, everyElement(greaterThanOrEqualTo(0)), reason: 'the old peer connections are closed: $log');
      final lastClose = closes.reduce((a, b) => a > b ? a : b);
      for (final cryptor in cryptors) {
        expect(
          log.indexOf('${cryptor.name} released'),
          greaterThan(lastClose),
          reason: '${cryptor.name} is released after the old peer connections closed: $log',
        );
      }
    }

    test('a default full reconnect releases nothing before the old peer connections are closed', () async {
      final (sending, receiving) = await connectRecorded();
      final oldPeerConnections = peerConnections.toList();
      expect(oldPeerConnections, isNotEmpty);

      // a full reconnect re-joins and publishes the track again, which fails
      final handlers = recorded.wsConnector.handlers;
      recorded.engine.fullReconnectOnNext = true;
      recorded.wsConnector.onDispose();
      for (var i = 0; i < 200 && identical(recorded.wsConnector.handlers, handlers); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await recorded.answerJoin();
      for (var i = 0; i < 200 && uncaught.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await settle();

      expect(uncaught, contains(isA<StateError>()), reason: 'the republication failed');
      expectReleasedAfterClose([sending, receiving], oldPeerConnections);
    });

    test('disposing the room releases nothing before its peer connections are closed', () async {
      final (sending, receiving) = await connectRecorded();
      final oldPeerConnections = peerConnections.toList();
      // the local publication left the participant without being unpublished
      recorded.room.localParticipant!.trackPublications.clear();

      await recorded.room.dispose();
      await settle();

      expectReleasedAfterClose([sending, receiving], oldPeerConnections);
    });

    test('the room closing releases nothing before its peer connections are closed', () async {
      final (sending, receiving) = await connectRecorded();
      final oldPeerConnections = peerConnections.toList();
      recorded.room.localParticipant!.trackPublications.clear();

      serverDisconnects(recorded);
      await recorded.room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expectReleasedAfterClose([sending, receiving], oldPeerConnections);
    });
  });

  test('an unsubscribed remote track keeps its decryptor until the peer connections are closed', () async {
    await container.simulateRemoteParticipantJoin('remote');
    final remote = room.remoteParticipants['remote']!;
    final remoteTrack = RemoteAudioTrack(
      TrackSource.microphone,
      _FakeMediaStream('remote-stream'),
      _FakeMediaStreamTrack(),
      receiver: _FakeReceiver(),
    );
    final remotePublication = RemoteTrackPublication<RemoteAudioTrack>(
      participant: remote,
      info: lk_models.TrackInfo(
        sid: 'remote_mic_track_sid',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
        mimeType: 'audio/opus',
        encryption: lk_models.Encryption_Type.GCM,
      ),
      track: remoteTrack,
    );
    remote.addTrackPublication(remotePublication);
    final decryptor = factory.nextReceiver = _FakeFrameCryptor();
    [remote.events, room.events].emit(
      TrackSubscribedEvent(participant: remote, publication: remotePublication, track: remoteTrack),
    );
    await settle();
    expect(decryptor.isEnabled, isTrue);

    [remote.events, room.events].emit(
      TrackUnsubscribedEvent(participant: remote, publication: remotePublication, track: remoteTrack),
    );
    await settle();
    decryptor.report(rtc.FrameCryptorState.FrameCryptorStateOk);
    await settle();
    expect(decryptor.disposeCount, 0, reason: 'its receiver may still get frames');
    expect(decryptor.disableCount, 0);
    expect(stateEvents, isEmpty, reason: 'an unsubscribed track reports nothing more');

    serverDisconnects(container);
    await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await settle();
    expect(decryptor.disposeCount, 1);
    expect(decryptor.disableCount, 0);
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
  _FakeFrameCryptor? nextReceiver;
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

  @override
  Future<rtc.FrameCryptor> createFrameCryptorForRtpReceiver({
    required String participantId,
    required rtc.RTCRtpReceiver receiver,
    required rtc.Algorithm algorithm,
    required rtc.KeyProvider keyProvider,
  }) async => nextReceiver ?? _FakeFrameCryptor();
}

class _FakeFrameCryptor extends Fake implements rtc.FrameCryptor {
  _FakeFrameCryptor({this.name = 'encryptor', this.log});

  final String name;

  /// Where disabling and releasing are logged, in order.
  final List<String>? log;
  int disableCount = 0;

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
    if (!enabled) {
      disableCount++;
      log?.add('$name disabled');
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
    log?.add('$name released');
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

class _FakeReceiver extends Fake implements rtc.RTCRtpReceiver {}

/// Logs in [log] when it is closed, once.
class _RecordingPeerConnection extends MockPeerConnection {
  _RecordingPeerConnection(this.log) : id = 'peer connection ${_count++}';

  static var _count = 0;

  static PeerConnectionCreate creator(List<String> log, List<_RecordingPeerConnection> created) =>
      (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async {
        final pc = _RecordingPeerConnection(log);
        created.add(pc);
        return pc;
      };

  final List<String> log;
  final String id;
  var _closed = false;

  @override
  Future<void> close() async {
    if (!_closed) {
      _closed = true;
      log.add('$id closed');
    }
    await super.close();
  }
}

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
