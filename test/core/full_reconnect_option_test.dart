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

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/types/internal.dart';
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/peerconnection_mock.dart';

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

    Future<void> connect({lk_models.ClientConfiguration? clientConfiguration}) async {
      resetMockDataChannels();
      container = E2EContainer(roomOptions: const RoomOptions(allowFullReconnect: false));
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
}

/// Spin until the SDK opens a new signal socket, returning its URI.
Future<Uri> _awaitNewSocket(E2EContainer container, Object? previousHandlers) async {
  for (var i = 0; i < 200 && identical(container.wsConnector.handlers, previousHandlers); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(identical(container.wsConnector.handlers, previousHandlers), isFalse, reason: 'no new signal connection');
  return container.wsConnector.uri!;
}
