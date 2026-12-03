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

// Default RoomOptions: a full reconnect re-joins and republishes, a resume
// resumes. Written against the default options only, so it also runs on a
// tree without RoomOptions.allowFullReconnect.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/types/internal.dart';
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/peerconnection_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  final roomEvents = <RoomEvent>[];
  final engineEvents = <EngineEvent>[];

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    final e2eeManager = TestE2EEManager();
    await e2eeManager.setup(room);
    container.engine.setE2eeManager(e2eeManager);
    await container.connectRoom();
    roomEvents.clear();
    engineEvents.clear();
    room.events.listen(roomEvents.add);
    container.engine.events.listen(engineEvents.add);
  });

  tearDown(() async {
    await container.dispose();
  });

  Future<Uri> awaitNewSocket(Object? previousHandlers) async {
    for (var i = 0; i < 200 && identical(container.wsConnector.handlers, previousHandlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(container.wsConnector.handlers, previousHandlers), isFalse, reason: 'no new signal connection');
    return container.wsConnector.uri!;
  }

  test('a full reconnect request re-joins the room', () async {
    final firstHandlers = container.wsConnector.handlers;
    container.engine.fullReconnectOnNext = true;
    container.wsConnector.onDispose();

    final joinUri = await awaitNewSocket(firstHandlers);
    expect(joinUri.queryParameters['reconnect'], isNull, reason: 'a full reconnect re-joins');
    await container.answerJoin();
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    expect(roomEvents.whereType<RoomReconnectingEvent>(), hasLength(1));
    expect(engineEvents.whereType<EngineRestartedEvent>(), hasLength(1));
    expect(roomEvents.whereType<RoomDisconnectedEvent>(), isEmpty);
    expect(container.engine.isClosed, isFalse);
  });

  test('a peer connection failure re-joins the room', () async {
    final firstHandlers = container.wsConnector.handlers;
    await container.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed);

    final joinUri = await awaitNewSocket(firstHandlers);
    expect(joinUri.queryParameters['reconnect'], isNull);
    await container.answerJoin();
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    expect(roomEvents.whereType<RoomReconnectingEvent>(), hasLength(1));
    expect(roomEvents.whereType<RoomDisconnectedEvent>(), isEmpty);
  });

  test('a signal loss resumes the session', () async {
    final firstHandlers = container.wsConnector.handlers;
    container.wsConnector.onDispose();

    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(resumeUri.queryParameters['reconnect'], '1');
    container.wsConnector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(roomEvents.whereType<RoomResumingEvent>(), hasLength(1));
    expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty);
    expect(roomEvents.whereType<RoomDisconnectedEvent>(), isEmpty);
    expect(roomEvents.whereType<LocalTrackUnpublishedEvent>(), isEmpty);
    expect(roomEvents.whereType<LocalTrackPublishedEvent>(), isEmpty);
  });
}
