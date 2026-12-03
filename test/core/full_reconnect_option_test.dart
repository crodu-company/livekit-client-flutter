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

// RoomOptions.allowFullReconnect: false. A request that would re-join the room
// (and republish every local track on a new sender) ends the session with a
// single disconnect instead. A plain resume is not affected.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/transport.dart' show PeerConnectionCreate;
import 'package:livekit_client/src/exceptions.dart' as lk_exceptions show TimeoutException;
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/types/internal.dart';
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/peerconnection_mock.dart';
import 'signal_client_test.dart' show exampleUri, joinResponse, token;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('RoomOptions allows full reconnects by default', () {
    expect(const RoomOptions().allowFullReconnect, isTrue);
  });

  test('RoomOptions.copyWith keeps allowFullReconnect', () {
    const options = RoomOptions(allowFullReconnect: false);
    expect(options.copyWith(dynacast: true).allowFullReconnect, isFalse);
    expect(options.copyWith(allowFullReconnect: true).allowFullReconnect, isTrue);
  });

  group('with allowFullReconnect: false', () {
    late E2EContainer container;
    late Room room;
    late Engine engine;
    final roomEvents = <RoomEvent>[];
    final engineEvents = <EngineEvent>[];

    Future<void> connect({
      lk_models.ClientConfiguration? clientConfiguration,
      PeerConnectionCreate? peerConnectionCreate,
    }) async {
      resetMockDataChannels();
      container = E2EContainer(
        roomOptions: const RoomOptions(allowFullReconnect: false),
        peerConnectionCreate: peerConnectionCreate,
      );
      room = container.room;
      engine = container.engine;
      // An E2EE room connects with a copy of RoomOptions, the option must survive it.
      final e2eeManager = TestE2EEManager();
      await e2eeManager.setup(room);
      engine.setE2eeManager(e2eeManager);
      await container.connectRoom(clientConfiguration: clientConfiguration);
      roomEvents.clear();
      engineEvents.clear();
      room.events.listen(roomEvents.add);
      engine.events.listen(engineEvents.add);
    }

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

    void expectSingleLossDisconnect() {
      expect(engineEvents.whereType<EngineDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.disconnected);
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty);
      expect(engineEvents.whereType<EngineFullRestartingEvent>(), isEmpty);
      expect(engineEvents.whereType<EngineRestartedEvent>(), isEmpty, reason: 'rePublishAllTracks runs on restart');
      expect(engine.isClosed, isTrue);
    }

    tearDown(() async {
      await container.dispose();
    });

    test('the option survives the E2EE copy of RoomOptions', () async {
      await connect();
      expect(engine.roomOptions.allowFullReconnect, isFalse);
    });

    test('a full reconnect request disconnects instead of re-joining', () async {
      await connect();
      final socketUri = container.wsConnector.uri;

      engine.fullReconnectOnNext = true;
      container.wsConnector.onDispose();
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expectSingleLossDisconnect();
      expect(identical(container.wsConnector.uri, socketUri), isTrue, reason: 'no new signal connection');
    });

    test('a peer connection failure disconnects instead of re-joining', () async {
      await connect();
      final socketUri = container.wsConnector.uri;

      await engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed);
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expectSingleLossDisconnect();
      expect(identical(container.wsConnector.uri, socketUri), isTrue, reason: 'no new signal connection');
    });

    test('a server that disables resume ends the session on signal loss', () async {
      await connect(
        clientConfiguration: lk_models.ClientConfiguration(
          resumeConnection: lk_models.ClientConfigSetting.DISABLED,
        ),
      );
      final socketUri = container.wsConnector.uri;

      container.wsConnector.onDispose();
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expectSingleLossDisconnect();
      expect(identical(container.wsConnector.uri, socketUri), isTrue, reason: 'no new signal connection');
    });

    test('disconnect() during the close shares it', () async {
      await connect();

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      // the attempt is now inside the close, before its first await returns
      expect(engine.isClosed, isTrue);
      await room.disconnect().timeout(const Duration(seconds: 2));
      await settle();

      expectSingleLossDisconnect();
    });

    test('a peer failure during the first connect ends the session once', () async {
      resetMockDataChannels();
      container = E2EContainer(roomOptions: const RoomOptions(allowFullReconnect: false));
      room = container.room;
      engine = container.engine;
      roomEvents.clear();
      engineEvents.clear();
      room.events.listen(roomEvents.add);
      engine.events.listen(engineEvents.add);

      final stopwatch = Stopwatch()..start();
      Object? connectError;
      final connecting = room
          .connect(exampleUri, token, connectOptions: const ConnectOptions(timeouts: _twoSecondTimeouts))
          .then<void>((_) {}, onError: (Object error) => connectError = error);
      // the server answers the join, the primary peer connection then fails
      await Future<void>.delayed(const Duration(milliseconds: 1));
      container.wsConnector.onData(joinResponse.writeToBuffer());
      for (var i = 0; i < 100 && engine.subscriber == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      (engine.subscriber!.pc as MockPeerConnection).connectionState =
          rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed;

      await connecting;
      stopwatch.stop();
      await settle();

      expectSingleLossDisconnect();
      expect(connectError, isNotNull, reason: 'the first connect fails');
      expect(
        stopwatch.elapsed,
        lessThan(_twoSecondTimeouts.connection),
        reason: 'the wait for the peer ends with the session, not with its timeout',
      );
    });

    test('disconnect() during the close returns after the room cleanup', () async {
      await connect();
      final stopGate = Completer<void>();
      final mediaTrack = _addLocalTrack(room, stopGate: stopGate);

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      var disconnected = false;
      final disconnecting = room.disconnect().then((_) => disconnected = true);
      await settle();
      expect(mediaTrack.stopStarted, isTrue, reason: 'the room cleanup is stopping the track');
      expect(disconnected, isFalse, reason: 'disconnect() returns once the room is clean');

      stopGate.complete();
      await disconnecting.timeout(const Duration(seconds: 2));
      await settle();

      expect(room.localParticipant, isNull);
      expectSingleLossDisconnect();
    });

    test('connect() after the session ended waits for the room cleanup', () async {
      await connect();
      final stopGate = Completer<void>();
      _addLocalTrack(room, stopGate: stopGate);

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      await settle();
      final handlers = container.wsConnector.handlers;
      final reconnecting = room.connect(exampleUri, token);
      await settle();
      expect(
        identical(container.wsConnector.handlers, handlers),
        isTrue,
        reason: 'no new connection while the previous session is cleaned up',
      );

      stopGate.complete();
      await _awaitNewSocket(container, handlers);
      await container.answerJoin();
      await reconnecting.timeout(const Duration(seconds: 2));
      await settle();

      expect(room.connectionState, ConnectionState.connected);
      expect(engine.isClosed, isFalse);
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
    });

    test('a connect() the close ends returns once the session is torn down', () async {
      resetMockDataChannels();
      container = E2EContainer(
        roomOptions: const RoomOptions(allowFullReconnect: false),
        peerConnectionCreate: _SlowClosePeerConnection.create,
      );
      room = container.room;
      engine = container.engine;
      roomEvents.clear();
      engineEvents.clear();
      room.events.listen(roomEvents.add);
      engine.events.listen(engineEvents.add);
      final closeGate = _SlowClosePeerConnection.closeGate = Completer<void>();
      addTearDown(() => _SlowClosePeerConnection.closeGate = null);

      var failed = false;
      final connecting = room
          .connect(exampleUri, token, connectOptions: const ConnectOptions(timeouts: _twoSecondTimeouts))
          .then<void>((_) {}, onError: (Object _) => failed = true);
      // the server answers the join, the primary peer connection then fails
      await Future<void>.delayed(const Duration(milliseconds: 1));
      container.wsConnector.onData(joinResponse.writeToBuffer());
      for (var i = 0; i < 100 && engine.subscriber == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      (engine.subscriber!.pc as MockPeerConnection).connectionState =
          rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      await settle();
      expect(engine.isClosed, isTrue, reason: 'the close has started');
      expect(failed, isFalse, reason: 'the peer connections of the session are still closing');

      closeGate.complete();
      await connecting.timeout(const Duration(seconds: 2));
      expect(failed, isTrue);

      // the app retries right away: the new session must survive the old one
      final handlers = container.wsConnector.handlers;
      final retrying = room.connect(exampleUri, token);
      await _awaitNewSocket(container, handlers);
      await container.answerJoin();
      await retrying.timeout(const Duration(seconds: 2));
      await settle();

      expect(room.connectionState, ConnectionState.connected);
      expect(engine.isClosed, isFalse);
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(engineEvents.whereType<EngineDisconnectedEvent>(), hasLength(1));
    });

    test('disconnect() while the close stops the signal waits for the close and the room cleanup', () async {
      await connect();
      final mediaTrack = _addLocalTrack(room, stopGate: Completer<void>()..complete());
      final cancelGate = Completer<void>();
      container.client.connectivitySubscription = _GatedSubscription(cancelGate);

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      await settle();
      expect(engine.connectionState, ConnectionState.disconnected, reason: 'the signal is already closed');
      var disconnected = false;
      final disconnecting = room.disconnect().then((_) => disconnected = true);
      await settle();
      expect(disconnected, isFalse, reason: 'the close has not finished');

      cancelGate.complete();
      await disconnecting.timeout(const Duration(seconds: 2));
      expect(mediaTrack.stopStarted, isTrue, reason: 'disconnect() returns after the room cleanup');
      expect(room.localParticipant?.trackPublications, anyOf(isNull, isEmpty));
      await settle();
      expectSingleLossDisconnect();
    });

    test('a track that fails to stop does not keep the close from ending the session', () async {
      await connect();
      final failing = _addLocalTrack(room, stopGate: Completer<void>()..complete(), stopError: StateError('stop'));
      final other = _addLocalTrack(room, stopGate: Completer<void>()..complete(), sid: 'local_mic_track_sid_2');
      final socket = container.wsConnector.socket!;

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expect(failing.stopStarted, isTrue);
      expect(other.stopStarted, isTrue, reason: 'the other track is stopped all the same');
      expect(socket.isDisposed, isTrue, reason: 'the signal connection is closed');
      expectSingleLossDisconnect();
    });

    test('disconnect() counts its limit from when it starts waiting', () async {
      await connect(peerConnectionCreate: _SlowClosePeerConnection.create);
      final closeGate = _SlowClosePeerConnection.closeGate = Completer<void>();
      addTearDown(() => _SlowClosePeerConnection.closeGate = null);

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      final uncaught = <Object>[];
      final outcome = _disconnectWithLimit(room, const Duration(milliseconds: 100), uncaught);
      // closing the peer connections takes longer than the limit
      await Future<void>.delayed(const Duration(milliseconds: 300));
      closeGate.complete();

      final error = await outcome.timeout(const Duration(seconds: 2));
      await settle();
      expect(uncaught, isEmpty);
      expect(error, isNull, reason: 'disconnect() completes');
      expect(room.localParticipant, isNull, reason: 'the room cleanup ran');
      expectSingleLossDisconnect();
    });

    test('a full reconnect the last attempt asks for ends the session once, with disconnect() running', () async {
      await connect(peerConnectionCreate: _SlowClosePeerConnection.create);
      final closeGate = _SlowClosePeerConnection.closeGate = Completer<void>();
      addTearDown(() => _SlowClosePeerConnection.closeGate = null);

      // every resume fails without asking for a full reconnect, but the last
      final lastAttempt = defaultRetryDelaysInMs.length;
      container.wsConnector.connectError = ConnectException('the resume failed', reason: ConnectionErrorReason.Timeout);
      engine.events.on<EngineAttemptReconnectEvent>((event) {
        if (event.attempt == lastAttempt) {
          container.wsConnector.connectError = const WebSocketException('Failed to connect');
        }
      });
      unawaited(_withoutRetryDelays(() => engine.handleReconnect(ClientDisconnectReason.signal)));
      for (var i = 0; i < 200 && !engine.isClosed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.isClosed, isTrue, reason: 'the last attempt hit the limit, the session is being torn down');
      expect(engine.connectionState, isNot(ConnectionState.connected));

      // the app hangs up while the peer connections are still closing
      final disconnecting = room.disconnect();
      await settle();
      closeGate.complete();
      await disconnecting.timeout(const Duration(seconds: 2));
      await settle();

      expect(engineEvents.whereType<EngineDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.reconnectAttemptsExceeded);
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty);
      expect(engine.isClosed, isTrue);
    });

    test('a resume that cannot be retried ends the session once, with disconnect() running', () async {
      await connect(peerConnectionCreate: _SlowClosePeerConnection.create);
      final closeGate = _SlowClosePeerConnection.closeGate = Completer<void>();
      addTearDown(() => _SlowClosePeerConnection.closeGate = null);

      container.wsConnector.connectError = CertificatePinningException(
        'pin mismatch',
        host: Uri.parse(exampleUri).host,
      );
      container.wsConnector.onDispose();
      for (var i = 0; i < 200 && engineEvents.whereType<EngineResumingEvent>().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // the failed resume is tearing the session down
      await settle();

      final disconnecting = room.disconnect();
      await settle();
      closeGate.complete();
      await disconnecting.timeout(const Duration(seconds: 2));
      await settle();

      expect(engineEvents.whereType<EngineDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.signalingConnectionFailure);
      expect(engine.isClosed, isTrue);
    });

    test('disconnect() during the first connect ends the session once', () async {
      resetMockDataChannels();
      container = E2EContainer(roomOptions: const RoomOptions(allowFullReconnect: false));
      room = container.room;
      engine = container.engine;
      roomEvents.clear();
      engineEvents.clear();
      room.events.listen(roomEvents.add);
      engine.events.listen(engineEvents.add);

      final stopwatch = Stopwatch()..start();
      Object? connectError;
      final connecting = room
          .connect(exampleUri, token, connectOptions: const ConnectOptions(timeouts: _twoSecondTimeouts))
          .then<void>((_) {}, onError: (Object error) => connectError = error);
      // the server does not answer the join, the app hangs up and the server
      // answers its leave
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final disconnecting = room.disconnect();
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.DISCONNECT,
            reason: lk_models.DisconnectReason.CLIENT_INITIATED,
          ),
        ).writeToBuffer(),
      );
      await disconnecting.timeout(const Duration(seconds: 2));
      await connecting.timeout(const Duration(seconds: 4));
      stopwatch.stop();
      await settle();

      expect(connectError, isNotNull, reason: 'the first connect fails');
      expect(
        stopwatch.elapsed,
        lessThan(_twoSecondTimeouts.connection),
        reason: 'the wait for the join ends with the session, not with its timeout',
      );
      expect(engineEvents.whereType<EngineDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.clientInitiated);
      expect(engine.isClosed, isTrue);
    });

    test('engine.disconnect() during the close waits for it', () async {
      await connect();

      engine.fullReconnectOnNext = true;
      unawaited(engine.attemptReconnect(ClientDisconnectReason.reconnectRetry));
      await engine.disconnect().timeout(const Duration(seconds: 2));
      await settle();
      expectSingleLossDisconnect();
    });

    test('a request after disconnect() is ignored', () async {
      await connect();

      final disconnecting = room.disconnect();
      // the server answers the client's leave
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.DISCONNECT,
            reason: lk_models.DisconnectReason.CLIENT_INITIATED,
          ),
        ).writeToBuffer(),
      );
      await disconnecting;
      engine.fullReconnectOnNext = true;
      await engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed);
      await engine.attemptReconnect(ClientDisconnectReason.reconnectRetry);
      await settle();

      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.clientInitiated);
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty);
    });

    test('a full reconnect requested mid-resume disconnects after the resume', () async {
      await connect();

      final firstHandlers = container.wsConnector.handlers;
      container.wsConnector.onDispose();
      final resumeUri = await _awaitNewSocket(container, firstHandlers);
      expect(resumeUri.queryParameters['reconnect'], '1');

      // What a server `Leave{RECONNECT}` mid-resume does.
      engine.fullReconnectOnNext = true;
      container.wsConnector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expect(roomEvents.whereType<RoomResumingEvent>(), isNotEmpty);
      expectSingleLossDisconnect();
      expect(identical(container.wsConnector.uri, resumeUri), isTrue, reason: 'no re-join after the resume');
    });

    test('a resume that fails at the transport ends the session', () async {
      await connect();

      // a failed resume at the WebSocket layer escalates to a full reconnect
      container.wsConnector.connectError = const WebSocketException('Failed to connect');
      container.wsConnector.onDispose();
      await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 3));
      await settle();

      expect(roomEvents.whereType<RoomResumingEvent>(), hasLength(1));
      expectSingleLossDisconnect();
      expect(container.wsConnector.uri!.queryParameters['reconnect'], '1', reason: 'only the resume was attempted');
    });

    test('a plain resume still resumes', () async {
      await connect();

      final firstHandlers = container.wsConnector.handlers;
      container.wsConnector.onDispose();
      final resumeUri = await _awaitNewSocket(container, firstHandlers);
      expect(resumeUri.queryParameters['reconnect'], '1');
      container.wsConnector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
      await settle();

      expect(roomEvents.whereType<RoomDisconnectedEvent>(), isEmpty);
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty);
      expect(roomEvents.whereType<LocalTrackUnpublishedEvent>(), isEmpty);
      expect(roomEvents.whereType<LocalTrackPublishedEvent>(), isEmpty);
      expect(engine.isClosed, isFalse);
      expect(room.connectionState, ConnectionState.connected);
    });
  });

  group('Room.disconnect() with default options', () {
    test('a leave the server does not answer still cleans up the room', () async {
      resetMockDataChannels();
      final container = E2EContainer();
      addTearDown(container.dispose);
      await container.connectRoom();

      final uncaught = <Object>[];
      final error = await _disconnectWithLimit(container.room, const Duration(milliseconds: 100), uncaught);

      expect(error, isA<LiveKitException>(), reason: 'no answer to the leave within the limit');
      expect(uncaught, isEmpty);
      expect(container.room.localParticipant, isNull, reason: 'the room cleanup ran');
    });

    test('a track that fails to stop after the limit keeps the timeout and closes the socket', () async {
      resetMockDataChannels();
      final container = E2EContainer();
      addTearDown(container.dispose);
      await container.connectRoom();
      final failing = _addLocalTrack(
        container.room,
        stopGate: Completer<void>()..complete(),
        stopError: StateError('stop'),
      );
      final other = _addLocalTrack(
        container.room,
        stopGate: Completer<void>()..complete(),
        sid: 'local_mic_track_sid_2',
      );
      final socket = container.wsConnector.socket!;

      final uncaught = <Object>[];
      final error = await _disconnectWithLimit(container.room, const Duration(milliseconds: 100), uncaught);

      expect(error, isA<lk_exceptions.TimeoutException>(), reason: 'the caller gets the timeout, not the stop failure');
      expect(uncaught, isEmpty);
      expect(failing.stopStarted, isTrue);
      expect(other.stopStarted, isTrue, reason: 'the other track is stopped all the same');
      expect(socket.isDisposed, isTrue, reason: 'the signal connection is closed');
      expect(container.engine.connectionState, ConnectionState.disconnected);
      expect(container.room.localParticipant, isNull, reason: 'the room cleanup ran to the end');
    });

    test('a remote track that never stops keeps neither the local tracks nor the transport open', () async {
      resetMockDataChannels();
      final container = E2EContainer();
      addTearDown(container.dispose);
      await container.connectRoom();
      final remoteStopGate = Completer<void>();
      // runs before the container is disposed
      addTearDown(() => remoteStopGate.isCompleted ? null : remoteStopGate.complete());
      final remote = await _addRemoteTrack(container, stopGate: remoteStopGate);
      final local = _addLocalTrack(container.room, stopGate: Completer<void>()..complete());
      final socket = container.wsConnector.socket!;

      final uncaught = <Object>[];
      final outcome = _disconnectWithLimit(
        container.room,
        const Duration(milliseconds: 100),
        uncaught,
        cleanUpStepLimit: const Duration(milliseconds: 100),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(remote.stopStarted, isTrue, reason: 'the remote track is being stopped');
      expect(remoteStopGate.isCompleted, isFalse, reason: 'and never stops');
      expect(local.stopStarted, isTrue, reason: 'the local capture is stopped all the same');
      expect(socket.isDisposed, isTrue, reason: 'the signal connection is closed');
      expect(container.engine.publisher, isNull, reason: 'the peer connections are closed');
      expect(container.engine.subscriber, isNull);

      final error = await outcome.timeout(const Duration(seconds: 2));
      expect(error, isA<lk_exceptions.TimeoutException>(), reason: 'disconnect() returns, with the timeout');
      expect(uncaught, isEmpty);
      expect(container.room.localParticipant, isNull, reason: 'the room cleanup ran to the end');
      expect(container.room.remoteParticipants, isEmpty);
    });
  });
}

/// The limit of one step of the room cleanup that may hang (stopping a track),
/// as set in the SDK.
const _cleanUpStepTimeout = Duration(seconds: 5);

/// Runs [body] with the reconnect delays (jitter included, all under 8 s) cut
/// to nothing; longer timers, such as the timeouts, are kept.
Future<T> _withoutRetryDelays<T>(Future<T> Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) =>
        parent.createTimer(zone, duration < const Duration(seconds: 8) ? Duration.zero : duration, callback),
  ),
);

/// A subscribed remote microphone track of a new remote participant; stopping
/// it ends only once [stopGate] completes.
Future<_HangingRemoteAudioTrack> _addRemoteTrack(E2EContainer container, {required Completer<void> stopGate}) async {
  await container.simulateRemoteParticipantJoin('remote');
  final participant = container.room.remoteParticipants['remote']!;
  final track = _HangingRemoteAudioTrack(_FakeMediaStream('remote-stream'), _FakeMediaStreamTrack(stopGate), stopGate);
  participant.addTrackPublication(
    RemoteTrackPublication<RemoteAudioTrack>(
      participant: participant,
      info: lk_models.TrackInfo(
        sid: 'remote_mic_track_sid',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
      ),
      track: track,
    ),
  );
  return track;
}

class _HangingRemoteAudioTrack extends RemoteAudioTrack {
  _HangingRemoteAudioTrack(rtc.MediaStream stream, rtc.MediaStreamTrack mediaTrack, this.stopGate)
    : super(TrackSource.microphone, stream, mediaTrack);

  final Completer<void> stopGate;
  bool stopStarted = false;

  @override
  Future<bool> stop() async {
    stopStarted = true;
    await stopGate.future;
    return super.stop();
  }
}

/// Spin until the SDK opens a new signal socket, returning its URI.
Future<Uri> _awaitNewSocket(E2EContainer container, Object? previousHandlers) async {
  for (var i = 0; i < 200 && identical(container.wsConnector.handlers, previousHandlers); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(identical(container.wsConnector.handlers, previousHandlers), isFalse, reason: 'no new signal connection');
  return container.wsConnector.uri!;
}

const _twoSecondTimeouts = Timeouts(
  connection: Duration(seconds: 2),
  debounce: Duration(milliseconds: 20),
  publish: Duration(seconds: 2),
  subscribe: Duration(seconds: 2),
  peerConnection: Duration(seconds: 2),
  iceRestart: Duration(seconds: 2),
);

/// Room.disconnect() waits up to 10 s for the engine; in here that limit is
/// [limit], and the limit of a cleanup step is [cleanUpStepLimit] when given.
/// Completes with the error disconnect() ended with, or null. Errors nobody
/// handled go to [uncaught].
Future<Object?> _disconnectWithLimit(
  Room room,
  Duration limit,
  List<Object> uncaught, {
  Duration? cleanUpStepLimit,
}) {
  Duration limited(Duration duration) {
    if (duration == const Duration(seconds: 10)) return limit;
    if (cleanUpStepLimit != null && duration == _cleanUpStepTimeout) return cleanUpStepLimit;
    return duration;
  }

  final outcome = Completer<Object?>();
  runZonedGuarded(
    () {
      unawaited(
        room.disconnect().then(
          (_) => outcome.complete(null),
          onError: (Object error) => outcome.complete(error),
        ),
      );
    },
    (error, _) => uncaught.add(error),
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) => parent.createTimer(zone, limited(duration), callback),
    ),
  );
  return outcome.future;
}

/// A published microphone track whose capture stops only once [stopGate]
/// completes. With [stopError], stopping the track then fails with it.
_FakeMediaStreamTrack _addLocalTrack(
  Room room, {
  required Completer<void> stopGate,
  Object? stopError,
  String sid = 'local_mic_track_sid',
}) {
  final mediaTrack = _FakeMediaStreamTrack(stopGate);
  final track = _FakeLocalAudioTrack(
    _FakeMediaStream('mic-stream'),
    mediaTrack,
    stopError: stopError,
  );
  final participant = room.localParticipant!;
  participant.addTrackPublication(
    LocalTrackPublication<LocalAudioTrack>(
      participant: participant,
      info: lk_models.TrackInfo(
        sid: sid,
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
      ),
      track: track,
    ),
  );
  return mediaTrack;
}

class _FakeLocalAudioTrack extends LocalAudioTrack {
  _FakeLocalAudioTrack(rtc.MediaStream stream, rtc.MediaStreamTrack mediaTrack, {this.stopError})
    : super(TrackSource.microphone, stream, mediaTrack, const AudioCaptureOptions());

  final Object? stopError;

  @override
  Future<bool> stop() async {
    final stopped = await super.stop();
    final error = stopError;
    if (error != null) throw error;
    return stopped;
  }
}

/// A connectivity subscription that is cancelled only once [gate] completes.
class _GatedSubscription extends Fake implements StreamSubscription<List<ConnectivityResult>> {
  _GatedSubscription(this.gate);

  final Completer<void> gate;

  @override
  Future<void> cancel() => gate.future;
}

class _SlowClosePeerConnection extends MockPeerConnection {
  static Completer<void>? closeGate;

  static Future<rtc.RTCPeerConnection> create(
    Map<String, dynamic> configuration, [
    Map<String, dynamic>? constraints,
  ]) async => _SlowClosePeerConnection();

  @override
  Future<void> close() async {
    await closeGate?.future;
    await super.close();
  }
}

class _FakeMediaStream extends Fake implements rtc.MediaStream {
  _FakeMediaStream(this.id);

  @override
  final String id;

  @override
  Future<void> dispose() async {}
}

class _FakeMediaStreamTrack extends Fake implements rtc.MediaStreamTrack {
  _FakeMediaStreamTrack(this.stopGate);

  final Completer<void> stopGate;
  bool stopStarted = false;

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
  Future<void> stop() async {
    stopStarted = true;
    await stopGate.future;
  }

  @override
  Future<void> dispose() async {}

  @override
  String get id => 'mic-1';

  @override
  String get kind => 'audio';
}
