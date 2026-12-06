// Copyright 2024 LiveKit, Inc.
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

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/websocket.dart';
import '../core/signal_client_test.dart';
import '../mock/peerconnection_mock.dart';

/// A websocket that records every outgoing [lk_rtc.SignalRequest] so tests can
/// assert on what the SDK actually sends to the server.
class _CapturingWebSocket extends LiveKitWebSocket {
  final List<lk_rtc.SignalRequest> sent = [];

  @override
  void send(List<int> data) => sent.add(lk_rtc.SignalRequest.fromBuffer(data));
}

class _CapturingConnector {
  final socket = _CapturingWebSocket();
  WebSocketEventHandlers? handlers;

  WebSocketOnData get onData => handlers!.onData!;

  Future<LiveKitWebSocket> connect(
    Uri uri, {
    WebSocketEventHandlers? options,
    Map<String, String>? headers,
    NetworkOptions? networkOptions,
  }) async {
    handlers = options;
    return socket;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _CapturingConnector connector;
  late Room room;

  Future<void> connectTestRoom({
    RoomOptions roomOptions = const RoomOptions(),
  }) async {
    connector = _CapturingConnector();
    final client = SignalClient(connector.connect);
    final engine = Engine(
      connectOptions: const ConnectOptions(),
      roomOptions: roomOptions,
      signalClient: client,
      peerConnectionCreate: MockPeerConnection.create,
    );
    room = Room(engine: engine);

    final connectFuture = room.connect(exampleUri, token);
    Future.delayed(const Duration(milliseconds: 1), () {
      connector.onData(joinResponse.writeToBuffer());
      connector.onData(offerResponse.writeToBuffer());
    });
    await connectFuture;

    connector.onData(participantJoinResponse.writeToBuffer());
    await room.events.waitFor<ParticipantConnectedEvent>(duration: const Duration(seconds: 1));
  }

  setUp(() async {
    // adaptiveStream defaults to false, so no visibility timer runs and the
    // emitted settings depend only on the explicit enable/disable preference.
    await connectTestRoom();
  });

  tearDown(() async {
    await room.dispose();
  });

  /// The most recent [lk_rtc.UpdateTrackSettings] the SDK sent for [sid], if any.
  lk_rtc.UpdateTrackSettings? lastSettingsFor(String sid) {
    final matches = connector.socket.sent
        .where((r) => r.hasTrackSetting() && r.trackSetting.trackSids.contains(sid))
        .toList();
    return matches.isEmpty ? null : matches.last.trackSetting;
  }

  group('enable/disable wiring', () {
    test('disable() then enable() emit the disabled flag through the real publication path', () async {
      final participant = room.remoteParticipants.values.first;
      const sid = 'TR_remote_pub_test';
      final pub = RemoteTrackPublication<RemoteVideoTrack>(
        participant: participant,
        info: lk_models.TrackInfo(
          sid: sid,
          name: 'video',
          type: lk_models.TrackType.VIDEO,
        ),
      );
      addTearDown(() async => await pub.dispose());

      // No explicit preference yet: enabled by default, nothing sent.
      expect(pub.enabled, isTrue);
      expect(lastSettingsFor(sid), isNull);

      await pub.disable();
      final disabled = lastSettingsFor(sid);
      expect(disabled, isNotNull, reason: 'disable() should send an UpdateTrackSettings');
      expect(disabled!.disabled, isTrue);
      expect(disabled.trackSids, [sid]);
      // The default video path resolves to HIGH quality.
      expect(disabled.quality, lk_models.VideoQuality.HIGH);
      expect(pub.enabled, isFalse);

      await pub.enable();
      final enabled = lastSettingsFor(sid);
      expect(enabled!.disabled, isFalse);
      expect(pub.enabled, isTrue);
    });

    test('repeated disable() is a no-op (no duplicate send)', () async {
      final participant = room.remoteParticipants.values.first;
      const sid = 'TR_remote_pub_dedup';
      final pub = RemoteTrackPublication<RemoteVideoTrack>(
        participant: participant,
        info: lk_models.TrackInfo(
          sid: sid,
          name: 'video',
          type: lk_models.TrackType.VIDEO,
        ),
      );
      addTearDown(() async => await pub.dispose());

      await pub.disable();
      final countAfterFirst = connector.socket.sent
          .where((r) => r.hasTrackSetting() && r.trackSetting.trackSids.contains(sid))
          .length;

      await pub.disable();
      final countAfterSecond = connector.socket.sent
          .where((r) => r.hasTrackSetting() && r.trackSetting.trackSids.contains(sid))
          .length;

      expect(countAfterFirst, 1);
      expect(countAfterSecond, 1, reason: 'a second disable() with no state change should not re-send');
    });

    test('enabled follows adaptive visibility when there is no explicit preference', () async {
      await room.dispose();
      await connectTestRoom(
        roomOptions: const RoomOptions(adaptiveStream: true),
      );

      final participant = room.remoteParticipants.values.first;
      const sid = 'TR_remote_pub_adaptive_hidden';
      final pub = RemoteTrackPublication<RemoteVideoTrack>(
        participant: participant,
        info: lk_models.TrackInfo(
          sid: sid,
          name: 'video',
          type: lk_models.TrackType.VIDEO,
        ),
      );
      addTearDown(() async => await pub.dispose());

      final stream = _FakeMediaStream('stream-$sid');
      final track = _FakeMediaStreamTrack(id: sid, kind: 'video');
      await stream.addTrack(track);

      expect(pub.enabled, isTrue);

      await pub.updateTrack(
        RemoteVideoTrack(
          TrackSource.camera,
          stream,
          track,
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(pub.enabled, isFalse);

      await pub.enable();
      expect(pub.enabled, isTrue, reason: 'an explicit enable still overrides adaptive visibility');
    });

    test('adaptive visibility is computed immediately when track is attached', () async {
      await room.dispose();
      await connectTestRoom(
        roomOptions: const RoomOptions(adaptiveStream: true),
      );

      final participant = room.remoteParticipants.values.first;
      const sid = 'TR_remote_pub_adaptive_initial';
      final pub = RemoteTrackPublication<RemoteVideoTrack>(
        participant: participant,
        info: lk_models.TrackInfo(
          sid: sid,
          name: 'video',
          type: lk_models.TrackType.VIDEO,
        ),
      );
      addTearDown(() async => await pub.dispose());

      final stream = _FakeMediaStream('stream-$sid');
      final track = _FakeMediaStreamTrack(id: sid, kind: 'video');
      await stream.addTrack(track);

      await pub.updateTrack(
        RemoteVideoTrack(
          TrackSource.camera,
          stream,
          track,
        ),
      );

      final initialSettings = lastSettingsFor(sid);
      expect(initialSettings, isNotNull);
      expect(initialSettings!.disabled, isTrue);

      await pub.setVideoQuality(VideoQuality.LOW);
      final manualSettings = lastSettingsFor(sid);
      expect(manualSettings!.disabled, isTrue, reason: 'manual video settings should keep hidden tracks disabled');
      expect(manualSettings.quality, lk_models.VideoQuality.LOW);
    });
  });

  group('setExternalView', () {
    const sid = 'TR_external_view';
    const adaptive = RoomOptions(adaptiveStream: true);
    // Longer than the 1500 ms debounce of hide / shrink updates.
    const afterDebounce = Duration(milliseconds: 1600);
    // One tick of the 300 ms visibility timer.
    const oneTick = Duration(milliseconds: 350);

    Future<void> useAdaptiveRoom(WidgetTester tester) => tester.runAsync(() async {
      await room.dispose();
      await connectTestRoom(roomOptions: adaptive);
    });

    // Runs [body] against a fresh video publication of a room with adaptive
    // stream [adaptiveStream]. testWidgets checks for pending timers before
    // tearDown callbacks run, so the publication is disposed here, in real time.
    void holdTest(
      String name,
      Future<void> Function(WidgetTester tester, RemoteTrackPublication<RemoteVideoTrack> pub) body, {
      bool adaptiveStream = true,
    }) {
      testWidgets(name, (tester) async {
        if (adaptiveStream) await useAdaptiveRoom(tester);
        final pub = RemoteTrackPublication<RemoteVideoTrack>(
          participant: room.remoteParticipants.values.first,
          info: lk_models.TrackInfo(sid: sid, name: 'video', type: lk_models.TrackType.VIDEO),
        );
        try {
          await body(tester, pub);
        } finally {
          await tester.runAsync(() => pub.dispose());
        }
      });
    }

    Future<RemoteVideoTrack> newVideoTrack() async {
      final stream = _FakeMediaStream('stream-$sid');
      final track = _FakeMediaStreamTrack(id: sid, kind: 'video');
      await stream.addTrack(track);
      return RemoteVideoTrack(TrackSource.camera, stream, track);
    }

    // Registers views of the given logical sizes (one density each, default 1)
    // on [track] and mounts them, like VideoTrackRenderers would. Calling it
    // again resizes the same views.
    Future<void> mountViews(
      WidgetTester tester,
      RemoteVideoTrack track,
      List<Size> sizes, {
      List<double>? densities,
    }) async {
      while (track.viewRegistrations.length < sizes.length) {
        track.addViewRegistration(
          pixelDensity: AdaptiveStreamPixelDensity.fixed(densities?[track.viewRegistrations.length] ?? 1.0),
        );
      }
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < sizes.length; i++)
                  SizedBox(
                    key: track.viewRegistrations[i].key,
                    width: sizes[i].width,
                    height: sizes[i].height,
                  ),
              ],
            ),
          ),
        ),
      );
    }

    Future<void> mountView(WidgetTester tester, RemoteVideoTrack track, Size size) => mountViews(tester, track, [size]);

    // Disposing a track needs real async time, which the fake clock of
    // testWidgets does not provide. Dispose the outgoing track up front; the
    // publication's own dispose of it is then an immediate no-op.
    Future<void> disposeOutgoing(WidgetTester tester, RemoteVideoTrack track) async {
      await tester.runAsync(() => track.dispose());
    }

    List<lk_rtc.UpdateTrackSettings> settingsSent() =>
        connector.socket.sent.where((r) => r.hasTrackSetting()).map((r) => r.trackSetting).toList();

    int subscriptionRequests() => connector.socket.sent.where((r) => r.hasSubscription()).length;

    void expectRequest(
      lk_rtc.UpdateTrackSettings? s, {
      required bool disabled,
      int? width,
      int? height,
      lk_models.VideoQuality? quality,
    }) {
      expect(s, isNotNull);
      expect(s!.disabled, disabled, reason: 'disabled in ${s.toProto3Json()}');
      expect(s.hasWidth() ? s.width : null, width, reason: 'width in ${s.toProto3Json()}');
      expect(s.hasHeight() ? s.height : null, height, reason: 'height in ${s.toProto3Json()}');
      expect(s.hasQuality() ? s.quality : null, quality, reason: 'quality in ${s.toProto3Json()}');
    }

    holdTest('keeps a track without views enabled at the external size', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      final subscriptionsBefore = subscriptionRequests();

      pub.setExternalView(const VideoDimensions(640, 360));
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);
      expect(pub.enabled, isTrue);

      pub.setExternalView(const VideoDimensions(320, 180));
      expectRequest(lastSettingsFor(sid), disabled: false, width: 320, height: 180);

      // The visibility timer and its debounce must not undo the hold.
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 320, height: 180);
      expect(subscriptionRequests(), subscriptionsBefore, reason: 'the subscription must stay untouched');
    });

    holdTest('release without views restores the request from before the hold', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      final before = lastSettingsFor(sid)!.deepCopy();

      pub.setExternalView(const VideoDimensions(640, 360));
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);
      pub.setExternalView(null);
      await tester.pump(afterDebounce);

      expect(lastSettingsFor(sid), before);
      expect(pub.enabled, isFalse);
    });

    holdTest('aggregates with view sizes per axis and returns to them on release', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 100);
      final before = lastSettingsFor(sid)!.deepCopy();

      pub.setExternalView(const VideoDimensions(200, 400));
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 400);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(lastSettingsFor(sid), before);
    });

    holdTest('a view that changes during the hold is honoured after the release', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);

      pub.setExternalView(const VideoDimensions(640, 360));
      await mountView(tester, track, const Size(500, 500));
      await tester.pump(oneTick);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 500);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 500, height: 500);
    });

    holdTest('a view that disappears during the hold leaves the track disabled after the release', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);

      pub.setExternalView(const VideoDimensions(640, 360));
      track.removeViewRegistration(track.viewRegistrations.single);
      await tester.pump(oneTick);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
    });

    holdTest('a manual quality set during the hold is kept and wins', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());

      pub.setExternalView(const VideoDimensions(640, 360));
      await pub.setVideoQuality(VideoQuality.LOW);
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.LOW);

      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.LOW);
      expect(pub.videoQuality, VideoQuality.LOW);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.LOW);
      expect(pub.videoQuality, VideoQuality.LOW);
    });

    holdTest('manual dimensions smaller than the external view win', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      await pub.setVideoDimensions(const VideoDimensions(160, 90));

      pub.setExternalView(const VideoDimensions(640, 360));
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 160, height: 90);
    });

    holdTest('an explicit disable() wins over the hold, before and during it', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());

      await pub.disable();
      pub.setExternalView(const VideoDimensions(640, 360));
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, width: 640, height: 360);
      expect(pub.enabled, isFalse);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);

      await pub.enable();
      pub.setExternalView(const VideoDimensions(640, 360));
      await pub.disable();
      expectRequest(lastSettingsFor(sid), disabled: true, width: 640, height: 360);
      await tester.pump(afterDebounce);
      expect(pub.enabled, isFalse);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
    });

    holdTest('an explicit enable() survives the release', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());

      pub.setExternalView(const VideoDimensions(640, 360));
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);
      await pub.enable();
      final sentBeforeRelease = settingsSent().length;

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(settingsSent().length, greaterThan(sentBeforeRelease), reason: 'the release must produce a new request');
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.HIGH);
      expect(pub.enabled, isTrue);
    });

    holdTest('does nothing while adaptive stream is off', adaptiveStream: false, (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      final sentBefore = settingsSent().length;

      pub.setExternalView(const VideoDimensions(640, 360));
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);

      // Nothing was stored: a later request carries no external size.
      await pub.disable();
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      await pub.enable();
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.HIGH);
    });

    holdTest('does nothing without a subscribed track', (tester, pub) async {
      final sentBefore = settingsSent().length;

      pub.setExternalView(const VideoDimensions(640, 360));
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
    });

    holdTest('does nothing after the subscription was withdrawn', (tester, pub) async {
      final track = await newVideoTrack();
      await pub.updateTrack(track);
      pub.setExternalView(const VideoDimensions(640, 360));

      await disposeOutgoing(tester, track);
      await pub.unsubscribe();
      await tester.pump(afterDebounce);
      final sentBefore = settingsSent().length;

      pub.setExternalView(const VideoDimensions(640, 360));
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
    });

    holdTest('replacing the track under the publication drops the hold', (tester, pub) async {
      final first = await newVideoTrack();
      await pub.updateTrack(first);
      pub.setExternalView(const VideoDimensions(640, 360));

      await disposeOutgoing(tester, first);
      await pub.updateTrack(await newVideoTrack());
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);

      // Releasing a hold that no longer exists sends nothing.
      final sentBefore = settingsSent().length;
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
    });

    holdTest('ignores invalid dimensions without a hold', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      final sentBefore = settingsSent().length;

      pub.setExternalView(const VideoDimensions(0, 360));
      pub.setExternalView(const VideoDimensions(640, 0));
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
    });

    holdTest('invalid dimensions leave an active hold untouched', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      pub.setExternalView(const VideoDimensions(640, 360));
      final sentBefore = settingsSent().length;

      for (final invalid in const [
        VideoDimensions(-1, 360),
        VideoDimensions(640, -1),
        VideoDimensions(0, 360),
        VideoDimensions(640, 0),
        VideoDimensions(65536, 360),
        VideoDimensions(640, 65536),
        VideoDimensions(3100000000, 3100000000),
      ]) {
        pub.setExternalView(invalid);
      }
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
    });

    testWidgets('does nothing for a subscribed audio track', (tester) async {
      await useAdaptiveRoom(tester);
      final pub = RemoteTrackPublication<RemoteAudioTrack>(
        participant: room.remoteParticipants.values.first,
        info: lk_models.TrackInfo(sid: sid, name: 'audio', type: lk_models.TrackType.AUDIO),
      );
      try {
        final stream = _FakeMediaStream('stream-$sid');
        final track = _FakeMediaStreamTrack(id: sid, kind: 'audio');
        await stream.addTrack(track);
        await pub.updateTrack(RemoteAudioTrack(TrackSource.microphone, stream, track));
        expect(pub.subscribed, isTrue);
        final settingsBefore = settingsSent().length;
        final subscriptionsBefore = subscriptionRequests();

        pub.setExternalView(const VideoDimensions(640, 360));
        expect(settingsSent().length, settingsBefore);
        pub.setExternalView(null);
        await tester.pump(afterDebounce);

        expect(settingsSent().length, settingsBefore);
        expect(subscriptionRequests(), subscriptionsBefore);
        expect(pub.enabled, isTrue);
      } finally {
        await tester.runAsync(() => pub.dispose());
      }
    });

    holdTest('a hold and the views of several densities share one aggregation in physical pixels', (tester, pub) async {
      final track = await newVideoTrack();
      // Physical sizes: 300x100 and 200x400.
      await mountViews(tester, track, const [Size(300, 100), Size(100, 200)], densities: const [1.0, 2.0]);
      await pub.updateTrack(track);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 400);

      // Width wins from the first view, height from the hold.
      pub.setExternalView(const VideoDimensions(250, 500));
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 500);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 400);
    });

    holdTest('fps is kept through the hold and the release', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      await pub.setVideoFPS(15);

      pub.setExternalView(const VideoDimensions(640, 360));
      expect(lastSettingsFor(sid)!.fps, 15);
      await tester.pump(afterDebounce);
      expect(lastSettingsFor(sid)!.fps, 15);

      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      expect(lastSettingsFor(sid)!.fps, 15);
    });

    holdTest('layer info that changes during the hold decides the request after the release', (tester, pub) async {
      lk_models.TrackInfo infoWithMediumLayer(int width, int height) => lk_models.TrackInfo(
        sid: sid,
        name: 'video',
        type: lk_models.TrackType.VIDEO,
        layers: [lk_models.VideoLayer(quality: lk_models.VideoQuality.MEDIUM, width: width, height: height)],
      );

      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      pub.updateFromInfo(infoWithMediumLayer(640, 360));
      await pub.updateTrack(track);
      await pub.setVideoQuality(VideoQuality.MEDIUM);
      // The view is smaller than the medium layer: it wins as dimensions.
      expectRequest(lastSettingsFor(sid), disabled: false, width: 300, height: 100);

      // The hold is not smaller than the medium layer: the quality wins.
      pub.setExternalView(const VideoDimensions(640, 360));
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.MEDIUM);

      // The medium layer shrinks below the view while the hold is active.
      pub.updateFromInfo(infoWithMediumLayer(160, 90));
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, quality: lk_models.VideoQuality.MEDIUM);
    });

    holdTest('a view resized right before the release is read at the release', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);
      pub.setExternalView(const VideoDimensions(640, 360));

      // No visibility tick runs between the resize and the release.
      await mountView(tester, track, const Size(500, 500));
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 500, height: 500);
    });

    holdTest('a quality set while an update is pending is not overwritten by it', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);
      pub.setExternalView(const VideoDimensions(640, 360));
      await mountView(tester, track, const Size(500, 500));
      await tester.pump(oneTick); // schedules a debounced update
      final from = settingsSent().length;

      await pub.setVideoQuality(VideoQuality.LOW);
      await tester.pump(afterDebounce);
      final later = settingsSent().skip(from).toList();
      expect(later, isNotEmpty);
      for (final request in later) {
        expect(request.quality, lk_models.VideoQuality.LOW, reason: request.toProto3Json().toString());
      }
    });

    holdTest('a disable() issued while an update is pending is not overwritten by it', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(300, 100));
      await pub.updateTrack(track);
      pub.setExternalView(const VideoDimensions(640, 360));
      await mountView(tester, track, const Size(500, 500));
      await tester.pump(oneTick); // schedules a debounced update
      final from = settingsSent().length;

      await pub.disable();
      await tester.pump(afterDebounce);
      final later = settingsSent().skip(from).toList();
      expect(later, isNotEmpty);
      for (final request in later) {
        expect(request.disabled, isTrue, reason: request.toProto3Json().toString());
      }
    });

    holdTest('a release followed by a hold at the already requested size reaches the server', (tester, pub) async {
      final track = await newVideoTrack();
      await mountView(tester, track, const Size(320, 180));
      await pub.updateTrack(track);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 320, height: 180);

      pub.setExternalView(const VideoDimensions(640, 360));
      expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);
      pub.setExternalView(null);
      pub.setExternalView(const VideoDimensions(320, 180));
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 320, height: 180);
    });

    holdTest('a release followed by a replaced track still reaches the server', (tester, pub) async {
      final first = await newVideoTrack();
      await mountView(tester, first, const Size(320, 180));
      await pub.updateTrack(first);

      pub.setExternalView(const VideoDimensions(640, 360));
      pub.setExternalView(null); // schedules 320x180, not sent yet
      await disposeOutgoing(tester, first);

      final second = await newVideoTrack();
      await mountView(tester, second, const Size(320, 180));
      await pub.updateTrack(second);
      await tester.pump(afterDebounce);
      expectRequest(lastSettingsFor(sid), disabled: false, width: 320, height: 180);
    });

    // While the outgoing track is being disposed (which can take a while), the
    // publication is already unsubscribed: nothing may be sent for it. The
    // disposal never completes inside these tests, which keeps that window open.
    group('while a subscription is being withdrawn', () {
      Future<void> holdWithChangedView(WidgetTester tester, RemoteTrackPublication<RemoteVideoTrack> pub) async {
        final track = await newVideoTrack();
        await mountView(tester, track, const Size(300, 100));
        await pub.updateTrack(track);
        pub.setExternalView(const VideoDimensions(640, 360));
        await mountView(tester, track, const Size(500, 500));
        await tester.pump(oneTick); // a debounced update is pending
      }

      holdTest('unsubscribe() sends no settings once it has started', (tester, pub) async {
        await holdWithChangedView(tester, pub);
        final from = settingsSent().length;
        final subscriptionsBefore = subscriptionRequests();

        unawaited(pub.unsubscribe());
        expect(subscriptionRequests(), subscriptionsBefore + 1);
        pub.setExternalView(const VideoDimensions(800, 600));
        await tester.pump(afterDebounce);
        expect(settingsSent().length, from);
      });

      holdTest('an explicit disable() sends no stale external size once unsubscribe() has started', (
        tester,
        pub,
      ) async {
        await pub.updateTrack(await newVideoTrack());
        pub.setExternalView(const VideoDimensions(640, 360));

        unawaited(pub.unsubscribe());
        await pub.disable();
        expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      });

      holdTest('a withdrawn subscription permission sends no settings once it has started', (tester, pub) async {
        await holdWithChangedView(tester, pub);
        final from = settingsSent().length;

        unawaited(pub.updateSubscriptionAllowed(false));
        pub.setExternalView(const VideoDimensions(800, 600));
        await tester.pump(afterDebounce);
        expect(settingsSent().length, from);
      });
    });

    holdTest('a track attached while the subscription is not allowed is requested once it is allowed', (
      tester,
      pub,
    ) async {
      await pub.updateSubscriptionAllowed(false);
      final from = settingsSent().length;

      // The order of RemoteParticipant.addSubscribedMediaTrack: the track is
      // attached first, the permission is granted right after.
      await pub.updateTrack(await newVideoTrack());
      expect(settingsSent().length, from, reason: 'nothing is sent while the subscription is not allowed');
      await pub.updateSubscriptionAllowed(true);

      // Before the first visibility tick, as for any other attached track.
      expect(settingsSent().length, from + 1);
      expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
    });

    holdTest('overlapping track replacements leave no visibility timer behind', (tester, pub) async {
      // holdTest fails with a pending timer if one outlives the dispose of pub.
      final first = await newVideoTrack();
      final second = await newVideoTrack();
      unawaited(pub.updateTrack(first));
      unawaited(pub.updateTrack(second));
      await tester.pump();
      await tester.pump(oneTick);
    });

    // A track replacement awaits the disposal of the outgoing track. Whatever
    // happened to the publication in the meantime, the replacement may resume
    // only if it is still the latest one of a live publication.
    group('a track replacement resumed after its await', () {
      // A track whose disposal waits for the returned completer, which keeps a
      // replacement of it suspended at its await.
      Future<(RemoteVideoTrack, Completer<void>)> newGatedVideoTrack() async {
        final track = await newVideoTrack();
        final gate = Completer<void>();
        // Dispose functions run last-added first: this one runs before the rest.
        track.onDispose(() => gate.future);
        return (track, gate);
      }

      // Lets [future] complete: the rest of a track disposal needs real async
      // time, the code resumed after it runs on the fake clock.
      Future<T> settle<T>(WidgetTester tester, Future<T> future) async {
        var done = false;
        unawaited(future.whenComplete(() => done = true));
        for (var i = 0; i < 50 && !done; i++) {
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
        }
        expect(done, isTrue, reason: 'the future did not complete');
        return future;
      }

      holdTest('starts no visibility timer when the publication was disposed meanwhile', (tester, pub) async {
        // holdTest fails with a pending timer if one outlives the dispose of pub.
        final (first, gate) = await newGatedVideoTrack();
        await pub.updateTrack(first);
        pub.setExternalView(const VideoDimensions(640, 360));

        final replacing = pub.updateTrack(await newVideoTrack());
        await tester.runAsync(() => pub.dispose());
        final from = settingsSent().length;

        gate.complete();
        expect(await settle(tester, replacing), isTrue);
        await tester.pump(afterDebounce);
        expect(settingsSent().length, from);
      });

      holdTest('does not keep an external view set for the track that replaced it', (tester, pub) async {
        final (first, gate) = await newGatedVideoTrack();
        await pub.updateTrack(first);

        final second = await newVideoTrack();
        final third = await newVideoTrack();
        final replacingFirst = pub.updateTrack(second); // waits for the disposal of first
        final replacingAgain = pub.updateTrack(third); // first is already being disposed
        expect(await settle(tester, replacingAgain), isTrue);
        expect(pub.track, third);

        // The external view of the third track.
        pub.setExternalView(const VideoDimensions(640, 360));
        expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);

        // The first replacement resumes and installs second over third.
        gate.complete();
        expect(await settle(tester, replacingFirst), isTrue);
        expect(pub.track, second);

        final from = settingsSent().length;
        await pub.disable();
        expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
        await tester.pump(afterDebounce);
        final later = settingsSent().skip(from).toList();
        expect(later, isNotEmpty);
        for (final request in later) {
          expect(request.hasWidth() || request.hasHeight(), isFalse, reason: request.toProto3Json().toString());
        }
        // The base class does not dispose a track replaced before it was installed.
        await tester.runAsync(() => third.dispose());
      });

      holdTest('sends nothing when the subscription permission was withdrawn meanwhile', (tester, pub) async {
        final (first, gate) = await newGatedVideoTrack();
        await pub.updateTrack(first);
        pub.setExternalView(const VideoDimensions(640, 360));
        expectRequest(lastSettingsFor(sid), disabled: false, width: 640, height: 360);

        final replacing = pub.updateTrack(await newVideoTrack()); // waits for the disposal of first
        final from = settingsSent().length;
        final withdrawing = pub.updateSubscriptionAllowed(false);
        expect(await settle(tester, withdrawing), isTrue);

        gate.complete();
        expect(await settle(tester, replacing), isTrue);
        await tester.pump(afterDebounce);
        expect(settingsSent().length, from, reason: 'nothing may be sent once the permission is withdrawn');
        expect(pub.subscribed, isFalse);
      });

      holdTest('ignores an external view set while the track is being replaced', (tester, pub) async {
        final (first, gate) = await newGatedVideoTrack();
        await pub.updateTrack(first);

        final replacing = pub.updateTrack(await newVideoTrack());
        final from = settingsSent().length;
        pub.setExternalView(const VideoDimensions(640, 360));
        expect(settingsSent().length, from, reason: 'the outgoing track is no longer observed');

        gate.complete();
        expect(await settle(tester, replacing), isTrue);
        // The new track has no views and no external view: it is hidden.
        expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
        await tester.pump(afterDebounce);
        expectRequest(lastSettingsFor(sid), disabled: true, quality: lk_models.VideoQuality.HIGH);
      });
    });

    holdTest('does nothing once the publication is disposed', (tester, pub) async {
      await pub.updateTrack(await newVideoTrack());
      pub.setExternalView(const VideoDimensions(640, 360));
      await tester.runAsync(() => pub.dispose());
      final sentBefore = settingsSent().length;

      pub.setExternalView(const VideoDimensions(800, 600));
      pub.setExternalView(null);
      await tester.pump(afterDebounce);
      expect(settingsSent().length, sentBefore);
    });
  });
}

class _FakeMediaStream extends rtc.MediaStream {
  final List<rtc.MediaStreamTrack> _tracks = [];

  _FakeMediaStream(String id) : super(id, 'fake-owner');

  @override
  bool? get active => true;

  @override
  Future<void> addTrack(rtc.MediaStreamTrack track, {bool addToNative = true}) async {
    _tracks.add(track);
  }

  @override
  Future<rtc.MediaStream> clone() async => _FakeMediaStream('${id}_clone');

  @override
  List<rtc.MediaStreamTrack> getAudioTracks() => _tracks.where((t) => t.kind == 'audio').toList();

  @override
  Future<void> getMediaTracks() async {}

  @override
  List<rtc.MediaStreamTrack> getTracks() => List<rtc.MediaStreamTrack>.from(_tracks);

  @override
  List<rtc.MediaStreamTrack> getVideoTracks() => _tracks.where((t) => t.kind == 'video').toList();

  @override
  Future<void> removeTrack(rtc.MediaStreamTrack track, {bool removeFromNative = true}) async {
    _tracks.remove(track);
  }
}

class _FakeMediaStreamTrack implements rtc.MediaStreamTrack {
  @override
  rtc.StreamTrackCallback? onEnded;

  @override
  rtc.StreamTrackCallback? onMute;

  @override
  rtc.StreamTrackCallback? onUnMute;

  @override
  bool enabled;

  @override
  final String id;

  @override
  final String kind;

  @override
  String? get label => '$kind-track';

  @override
  bool? get muted => false;

  _FakeMediaStreamTrack({
    required this.id,
    required this.kind,
    this.enabled = true,
  });

  @override
  Future<void> adaptRes(int width, int height) async {}

  @override
  Future<void> applyConstraints([Map<String, dynamic>? constraints]) async {}

  @override
  Future<ByteBuffer> captureFrame() {
    throw UnimplementedError();
  }

  @override
  Future<rtc.MediaStreamTrack> clone() async => _FakeMediaStreamTrack(id: id, kind: kind, enabled: enabled);

  @override
  Future<void> dispose() async {}

  @override
  Map<String, dynamic> getConstraints() => const {};

  @override
  Map<String, dynamic> getSettings() => const {};

  @override
  Future<bool> hasTorch() async => false;

  @override
  void enableSpeakerphone(bool enable) {}

  @override
  Future<void> setTorch(bool torch) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<bool> switchCamera() async => false;
}
