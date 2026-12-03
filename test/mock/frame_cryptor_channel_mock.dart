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

// ignore_for_file: implementation_imports

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:flutter_webrtc/src/native/rtc_dtmf_sender_impl.dart';
import 'package:flutter_webrtc/src/native/rtc_rtp_sender_impl.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/extensions.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'e2e_container.dart';
import 'e2ee_fake_manager.dart';

/// The native side of flutter_webrtc's frame cryptors, on the platform
/// channels, so the real `FrameCryptorImpl` runs: a state the native side
/// reports before the Dart callback is attached is lost, as on a device.
class FrameCryptorChannelMock {
  static const _methodChannel = MethodChannel('FlutterWebRTC.Method');

  TestDefaultBinaryMessenger get _messenger => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final calls = <MethodCall>[];
  final _sinks = <String, MockStreamHandlerEventSink>{};
  final _eventChannels = <EventChannel>[];
  int _created = 0;

  /// State the native side reports while `setEnabled(true)` runs.
  String? stateOnEnable;

  /// State the native side reports while `setEnabled(false)` runs.
  String? stateOnDisable;

  /// How long `setEnabled(true)` takes to answer after reporting [stateOnEnable].
  Duration enableLatency = Duration.zero;

  /// Holds the factory's answer until completed.
  Completer<void>? createGate;

  /// Makes the factory fail.
  bool failCreate = false;

  String get lastCryptorId => 'fc-$_created';

  void install() => _messenger.setMockMethodCallHandler(_methodChannel, _handle);

  void uninstall() {
    _messenger.setMockMethodCallHandler(_methodChannel, null);
    for (final channel in _eventChannels) {
      _messenger.setMockStreamHandler(channel, null);
    }
  }

  /// Native report of [state] ('new', 'ok', 'missingKey', ...) for [cryptorId].
  void report(String cryptorId, String state) => _sinks[cryptorId]?.success({
    'event': 'frameCryptionStateChanged',
    'state': state,
    'participantId': 'local',
  });

  List<Object?> enabledCalls(String cryptorId) => [
    for (final call in calls)
      if (call.method == 'frameCryptorSetEnabled' && (call.arguments as Map)['frameCryptorId'] == cryptorId)
        (call.arguments as Map)['enabled'],
  ];

  int disposeCount(String cryptorId) => calls
      .where((call) => call.method == 'frameCryptorDispose' && (call.arguments as Map)['frameCryptorId'] == cryptorId)
      .length;

  int get createCount => calls.where((call) => call.method == 'frameCryptorFactoryCreateFrameCryptor').length;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'createDataPacketCryptor':
        return {'dataCryptorId': 'data-cryptor'};
      case 'frameCryptorFactoryCreateFrameCryptor':
        final id = 'fc-${++_created}';
        final channel = EventChannel('FlutterWebRTC/frameCryptorEvent$id');
        _eventChannels.add(channel);
        _messenger.setMockStreamHandler(
          channel,
          MockStreamHandler.inline(onListen: (_, sink) => _sinks[id] = sink),
        );
        await createGate?.future;
        if (failCreate) {
          throw PlatformException(code: 'error', message: 'no encryptor');
        }
        return {'frameCryptorId': id};
      case 'frameCryptorSetEnabled':
        final args = call.arguments as Map;
        final state = stateOnEnable;
        if (args['enabled'] == true && state != null) {
          report(args['frameCryptorId'] as String, state);
          await Future<void>.delayed(enableLatency);
        }
        final disableState = stateOnDisable;
        if (args['enabled'] == false && disableState != null) {
          report(args['frameCryptorId'] as String, disableState);
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        return {'result': true};
      case 'frameCryptorSetKeyIndex':
        return {'result': true};
      case 'frameCryptorDispose':
        return {'result': 'success'};
      default:
        return null;
    }
  }
}

/// A connected room, a real [E2EEManager] and one encrypted local audio
/// publication whose sender is a native `RTCRtpSender`.
class SenderE2EEHarness {
  final channel = FrameCryptorChannelMock();
  late E2EContainer container;
  late Room room;
  late E2EEManager manager;
  late LocalAudioTrack track;
  late LocalTrackPublication<LocalAudioTrack> publication;
  final stateEvents = <TrackE2EEStateEvent>[];

  Future<void> setUp({lk_models.Encryption_Type encryption = lk_models.Encryption_Type.GCM}) async {
    channel.install();
    container = E2EContainer();
    room = container.room;
    await container.connectRoom();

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
    );
    await manager.setup(room);

    track = LocalAudioTrack(
      TrackSource.microphone,
      _FakeMediaStream('mic-stream'),
      _FakeMediaStreamTrack(),
      const AudioCaptureOptions(),
    );
    track.transceiver = _FakeTransceiver(
      RTCRtpSenderNative(
        'sender-1',
        null,
        RTCDTMFSenderNative('pc-1', 'sender-1'),
        rtc.RTCRtpParameters(),
        false,
        'pc-1',
      ),
    );
    final lp = room.localParticipant!;
    publication = LocalTrackPublication<LocalAudioTrack>(
      participant: lp,
      info: lk_models.TrackInfo(
        sid: 'local_mic_track_sid',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.MICROPHONE,
        encryption: encryption,
      ),
      track: track,
    );
    lp.addTrackPublication(publication);

    room.events.listen((event) {
      if (event is TrackE2EEStateEvent) stateEvents.add(event);
    });
  }

  Future<void> tearDown() async {
    await container.dispose();
    channel.uninstall();
  }

  void emitPublished() {
    final lp = room.localParticipant!;
    [lp.events, room.events].emit(LocalTrackPublishedEvent(participant: lp, publication: publication));
  }

  void emitUnpublished() {
    final lp = room.localParticipant!;
    [lp.events, room.events].emit(LocalTrackUnpublishedEvent(participant: lp, publication: publication));
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 200));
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
