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

@Timeout(Duration(seconds: 5))
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';

const _micTrackSid = 'local_mic_track_sid';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late _CountingLocalAudioTrack track;
  late _FakeMediaStreamTrack mediaTrack;

  Future<void> setUpRoom({required bool e2ee}) async {
    container = E2EContainer();
    room = container.room;
    if (e2ee) {
      final e2eeManager = TestE2EEManager();
      await e2eeManager.setup(room);
      container.engine.setE2eeManager(e2eeManager);
    }
    await container.connectRoom();

    mediaTrack = _FakeMediaStreamTrack(id: 'mic-1', kind: 'audio');
    track = _CountingLocalAudioTrack(
      _FakeMediaStream('mic-stream-1'),
      mediaTrack,
    );
    await track.start();

    final lp = room.localParticipant!;
    lp.addTrackPublication(
      LocalTrackPublication<LocalAudioTrack>(
        participant: lp,
        info: lk_models.TrackInfo(
          sid: _micTrackSid,
          type: lk_models.TrackType.AUDIO,
          source: lk_models.TrackSource.MICROPHONE,
        ),
        track: track,
      ),
    );
  }

  void sendRemoteMute({required bool muted}) {
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        mute: lk_rtc.MuteTrackRequest(sid: _micTrackSid, muted: muted),
      ).writeToBuffer(),
    );
  }

  tearDown(() async {
    await container.dispose();
  });

  group('remote mute in E2EE room', () {
    setUp(() => setUpRoom(e2ee: true));

    test('remote unmute is ignored', () async {
      await track.mute(stopOnMute: false);
      expect(track.muted, isTrue);
      expect(mediaTrack.enabled, isFalse);

      var unmutedEvents = 0;
      final cancel = room.events.on<TrackUnmutedEvent>((_) => unmutedEvents++);

      sendRemoteMute(muted: false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await cancel();

      expect(track.muted, isTrue);
      expect(mediaTrack.enabled, isFalse);
      expect(track.restartCount, 0);
      expect(unmutedEvents, 0);
    });

    test('remote mute still mutes the track', () async {
      expect(track.muted, isFalse);

      sendRemoteMute(muted: true);
      await room.events.waitFor<TrackMutedEvent>(duration: const Duration(seconds: 1));

      expect(track.muted, isTrue);
      expect(mediaTrack.enabled, isFalse);
    });
  });

  group('remote mute in room without E2EE', () {
    setUp(() => setUpRoom(e2ee: false));

    test('remote unmute unmutes the track', () async {
      await track.mute(stopOnMute: false);
      expect(track.muted, isTrue);

      sendRemoteMute(muted: false);
      await room.events.waitFor<TrackUnmutedEvent>(duration: const Duration(seconds: 1));

      expect(track.muted, isFalse);
      expect(mediaTrack.enabled, isTrue);
      expect(track.restartCount, 1);
    });

    test('remote mute mutes the track', () async {
      sendRemoteMute(muted: true);
      await room.events.waitFor<TrackMutedEvent>(duration: const Duration(seconds: 1));

      expect(track.muted, isTrue);
      expect(mediaTrack.enabled, isFalse);
    });
  });
}

/// Records [restartTrack] calls instead of re-acquiring the microphone,
/// which is not available in tests.
class _CountingLocalAudioTrack extends LocalAudioTrack {
  int restartCount = 0;

  _CountingLocalAudioTrack(rtc.MediaStream stream, rtc.MediaStreamTrack track)
    : super(TrackSource.microphone, stream, track, const AudioCaptureOptions());

  @override
  Future<void> restartTrack([LocalTrackOptions? options]) async {
    restartCount++;
  }
}

class _FakeMediaStream extends rtc.MediaStream {
  _FakeMediaStream(String id) : super(id, 'fake-owner');

  @override
  bool? get active => true;

  @override
  Future<void> addTrack(rtc.MediaStreamTrack track, {bool addToNative = true}) async {}

  @override
  Future<rtc.MediaStream> clone() async => _FakeMediaStream('${id}_clone');

  @override
  List<rtc.MediaStreamTrack> getAudioTracks() => [];

  @override
  Future<void> getMediaTracks() async {}

  @override
  List<rtc.MediaStreamTrack> getTracks() => [];

  @override
  List<rtc.MediaStreamTrack> getVideoTracks() => [];

  @override
  Future<void> removeTrack(rtc.MediaStreamTrack track, {bool removeFromNative = true}) async {}
}

class _FakeMediaStreamTrack implements rtc.MediaStreamTrack {
  @override
  rtc.StreamTrackCallback? onEnded;

  @override
  rtc.StreamTrackCallback? onMute;

  @override
  rtc.StreamTrackCallback? onUnMute;

  @override
  bool enabled = true;

  @override
  final String id;

  @override
  final String kind;

  @override
  String? get label => '$kind-track';

  @override
  bool? get muted => false;

  _FakeMediaStreamTrack({required this.id, required this.kind});

  @override
  Future<void> applyConstraints([Map<String, dynamic>? constraints]) async {}

  @override
  Future<rtc.MediaStreamTrack> clone() async => _FakeMediaStreamTrack(id: id, kind: kind);

  @override
  Future<void> dispose() async {}

  @override
  Future<void> adaptRes(int width, int height) async {}

  @override
  Map<String, dynamic> getConstraints() => const {};

  @override
  Map<String, dynamic> getSettings() => const {};

  @override
  Future<void> stop() async {}

  @override
  void enableSpeakerphone(bool enable) {}

  @override
  Future<ByteBuffer> captureFrame() => throw UnimplementedError();

  @override
  Future<bool> hasTorch() async => false;

  @override
  Future<void> setTorch(bool torch) async {}

  @override
  Future<bool> switchCamera() async => false;
}
