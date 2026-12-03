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

import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb, visibleForTesting;

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../core/engine.dart';
import '../core/room.dart';
import '../events.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../publication/local.dart';
import '../utils.dart';
import 'events.dart';
import 'key_provider.dart';
import 'options.dart';

/// The encryptor of a local publication, bound to the sender it was set up
/// on. Kept by [E2EEManager] while the publication is one of its participant's,
/// so its state can be read whether or not [TrackE2EEStateEvent] was observed.
class LocalTrackE2EEResult {
  LocalTrackE2EEResult._(this.publication, this.sender);

  final LocalTrackPublication publication;

  /// The sender the encryptor was created for.
  final RTCRtpSender sender;

  E2EEState? _state;
  Object? _error;
  bool _ready = false;

  /// The last state reported by the encryptor. Null until the encryptor is
  /// set up and has reported a state.
  E2EEState? get state => _ready ? _state : null;

  /// Why the encryptor could not be created, if it could not.
  Object? get error => _error;
}

/// Encryptors and decryptors are never disabled and are released (disposed,
/// which also stops them on the native side) only once their track can no
/// longer carry media: a local track once unpublished (its sender removed),
/// and every one once the engine has closed the peer connections it is bound
/// to, for a full reconnect or for the end of the session. A decryptor of an
/// unsubscribed track waits for the latter, its receiver may still get frames.
/// Released earlier, an encryptor would let the frames of a sender that still
/// sends go out in clear, and a decryptor would hand encrypted frames on.
class E2EEManager {
  Room? _room;
  final Map<Map<String, String>, FrameCryptor> _frameCryptors = {};
  // Decryptors of unsubscribed tracks, released with the peer connections.
  final List<FrameCryptor> _retiredFrameCryptors = [];
  final Map<LocalTrackPublication, LocalTrackE2EEResult> _localTrackResults = Map.identity();
  final BaseKeyProvider _keyProvider;
  final FrameCryptorFactory _frameCryptorFactory;
  final Algorithm _algorithm = Algorithm.kAesGcm;
  DataPacketCryptor? _dataPacketCryptor;
  bool _enabled = true;
  bool _encryptionEnabled = false;
  EventsListener<RoomEvent>? _listener;
  EventsListener<EngineEvent>? _engineListener;
  E2EEManager(
    this._keyProvider, {
    bool dcEncryptionEnabled = false,
    @visibleForTesting FrameCryptorFactory? cryptorFactory,
  }) : _frameCryptorFactory = cryptorFactory ?? frameCryptorFactory {
    _encryptionEnabled = dcEncryptionEnabled;
  }

  /// The encryptor result of a local [publication], or null when it is not
  /// encrypted, its encryptor is not being set up yet, it is no longer one of
  /// its participant's publications, or its encryptor was released with the
  /// peer connections (a full reconnect, the room closing).
  LocalTrackE2EEResult? localTrackE2EEResult(LocalTrackPublication publication) =>
      _isPublished(publication) ? _localTrackResults[publication] : null;

  // Whether [publication] is still in its participant's publications. A
  // publication leaves them before LocalTrackUnpublishedEvent, and a full
  // reconnect (rePublishAllTracks) replaces them without that event.
  static bool _isPublished(LocalTrackPublication publication) =>
      identical(publication.participant.trackPublications[publication.sid], publication);

  Future<void> setup(Room room) async {
    if (_room != room) {
      await _cleanUp();
      _room = room;
      _listener = _room!.createListener();
      _listener!
        ..on<LocalTrackPublishedEvent>((event) async {
          if (event.publication.encryptionType != EncryptionType.kNone &&
              !isAV1Codec(event.publication.track?.codec ?? '')) {
            await _addLocalTrackSender(event);
          }
          // a full reconnect publishes the tracks again without unpublishing
          // the previous publications
          _dropWithdrawnResults();
        })
        ..on<LocalTrackUnpublishedEvent>((event) async {
          _localTrackResults.remove(event.publication);
          // emitted once the track is off its sender
          await _releaseFrameCryptorsOf(event.participant.identity, event.publication.sid);
          _dropWithdrawnResults();
        })
        ..on<RoomReconnectedEvent>((_) async {
          // a full reconnect may not have published every track again
          _dropWithdrawnResults();
        })
        ..on<TrackSubscribedEvent>((event) async {
          final codec = event.publication.mimeType.split('/')[1];
          if (event.publication.encryptionType == EncryptionType.kNone || isAV1Codec(codec)) {
            // no need to setup frame cryptor
            return;
          }
          final frameCryptor = await _addRtpReceiver(
            receiver: event.track.receiver!,
            identity: event.participant.identity,
            sid: event.publication.sid,
          );
          if (kIsWeb) {
            await frameCryptor.updateCodec(codec.toLowerCase());
          }
          frameCryptor.onFrameCryptorStateChanged = (trackId, state) {
            if (kDebugMode) {
              print('Receiver::onFrameCryptorStateChanged: $state, trackId: $trackId');
            }
            final participant = event.participant;
            [event.participant.events, participant.room.events].emit(
              TrackE2EEStateEvent(
                participant: participant,
                publication: event.publication,
                state: _e2eeStateFromFrameCryptoState(state),
              ),
            );
          };
        })
        ..on<TrackUnsubscribedEvent>((event) async {
          await _retireFrameCryptorsOf(event.participant.identity, event.publication.sid);
        });
      // Not on RoomReconnectingEvent nor on RoomDisconnectedEvent: the first
      // comes before the old peer connections are closed, and every end of a
      // session closes them.
      _engineListener = room.engine.createListener()
        ..on<EnginePeerConnectionsClosedEvent>((_) async {
          await _releaseAll();
        });
      room.onDispose(() async {
        // with its peer connections still open, the room closes them right
        // after this and the engine's event releases every encryptor
        if (identical(_room, room) && !_hasPeerConnections(room.engine)) await _releaseAll();
      });
      _dataPacketCryptor ??= await dataPacketCryptorFactory.createDataPacketCryptor(
        algorithm: _algorithm,
        keyProvider: _keyProvider.keyProvider,
      );
    }
  }

  BaseKeyProvider get keyProvider => _keyProvider;

  Future<void> ratchetKey({String? participantId, int? keyIndex}) async {
    if (participantId != null) {
      await _keyProvider.ratchetKey(participantId, keyIndex);
    } else {
      await _keyProvider.ratchetSharedKey(keyIndex: keyIndex);
    }
  }

  static bool _hasPeerConnections(Engine engine) => engine.publisher != null || engine.subscriber != null;

  Future<void> _cleanUp() async {
    await _listener?.cancelAll();
    await _listener?.dispose();
    _listener = null;

    // the encryptors of the previous room go with its peer connections
    final engineListener = _engineListener;
    _engineListener = null;
    final engine = _room?.engine;
    final frameCryptors = _takeAll();
    if (engineListener == null || engine == null || !_hasPeerConnections(engine)) {
      await engineListener?.dispose();
      await _releaseFrameCryptors(frameCryptors);
    } else {
      await engineListener.cancelAll();
      engineListener.on<EnginePeerConnectionsClosedEvent>((_) async {
        await engineListener.dispose();
        await _releaseFrameCryptors(frameCryptors);
      });
    }

    await _dataPacketCryptor?.dispose();
    _dataPacketCryptor = null;
  }

  Future<void> _addLocalTrackSender(LocalTrackPublishedEvent event) async {
    final participant = event.participant;
    final publication = event.publication;
    final identity = participant.identity;
    // Read the sender once: the encryptor and its result belong to this sender
    // even if the track moves to another one while the setup runs.
    final sender = publication.track!.sender!;
    // already withdrawn from its participant: nothing to set up
    if (!_isPublished(publication)) return;
    final result = LocalTrackE2EEResult._(publication, sender);
    _localTrackResults[publication] = result;
    // False once the publication was withdrawn or the manager cleaned up.
    bool isCurrent() => identical(_localTrackResults[publication], result) && _isPublished(publication);
    // For a setup that releases its encryptor itself.
    void dropResult() {
      if (identical(_localTrackResults[publication], result)) _localTrackResults.remove(publication);
    }

    final FrameCryptor frameCryptor;
    try {
      // disabled until setEnabled(true): until then it changes nothing, and
      // it may be released at any time
      frameCryptor = await _frameCryptorFactory.createFrameCryptorForRtpSender(
        participantId: identity,
        sender: sender,
        algorithm: _algorithm,
        keyProvider: _keyProvider.keyProvider,
      );
    } catch (error) {
      logger.warning('_addLocalTrackSender: failed to create frame cryptor: $error');
      if (isCurrent()) {
        result._error = error;
      } else {
        dropResult();
      }
      return;
    }

    // Attach the callback before the encryptor is enabled so no state is lost.
    // States are recorded right away but emitted only once the setup completed.
    frameCryptor.onFrameCryptorStateChanged = (trackId, state) {
      if (kDebugMode) {
        print('Sender::onFrameCryptorStateChanged: $state, trackId:  $trackId');
      }
      if (!isCurrent()) return;
      result._state = _e2eeStateFromFrameCryptoState(state);
      if (result._ready) _emitLocalTrackState(event, result._state!);
    };

    if (!isCurrent()) {
      // never enabled, nothing goes through it yet
      dropResult();
      await _releaseFrameCryptor(frameCryptor);
      return;
    }
    // From here on it may be enabled: it stays in _frameCryptors, whatever
    // becomes of the setup, until its track is cut (unpublished, peer
    // connections closed), and whoever then takes it out releases it.
    final key = {identity: publication.sid};
    _frameCryptors[key] = frameCryptor;

    try {
      await frameCryptor.setEnabled(_enabled);
      logger.info('_addLocalTrackSender, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
      await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
      if (kIsWeb && publication.track!.codec != null) {
        await frameCryptor.updateCodec(publication.track!.codec!);
      }
    } catch (error) {
      logger.warning('_addLocalTrackSender: failed to set up frame cryptor: $error');
      // no result and no state; the encryptor goes with its track
      dropResult();
      return;
    }

    if (!isCurrent()) {
      // Withdrawn during the setup: the encryptor goes with its track, or
      // already went (unpublished, peer connections closed).
      dropResult();
      return;
    }
    result._ready = true;
    final state = result._state;
    if (state != null) _emitLocalTrackState(event, state);
  }

  void _emitLocalTrackState(LocalTrackPublishedEvent event, E2EEState state) {
    final participant = event.participant;
    [participant.events, participant.room.events].emit(
      TrackE2EEStateEvent(
        participant: participant,
        publication: event.publication,
        state: state,
      ),
    );
  }

  /// Releases every encryptor and drops every local result, once the peer
  /// connections are closed. They are taken out of the map before they are
  /// released: a setup still running finds nothing to release and releases
  /// its own.
  Future<void> _releaseAll() => _releaseFrameCryptors(_takeAll());

  List<FrameCryptor> _takeAll() {
    _localTrackResults.clear();
    final frameCryptors = [..._frameCryptors.values, ..._retiredFrameCryptors];
    _frameCryptors.clear();
    _retiredFrameCryptors.clear();
    return frameCryptors;
  }

  Future<void> _releaseFrameCryptors(List<FrameCryptor> frameCryptors) async {
    for (final frameCryptor in frameCryptors) {
      await _releaseFrameCryptor(frameCryptor);
    }
  }

  /// Releases the encryptors of the track [sid] of [identity], once the track
  /// is cut.
  Future<void> _releaseFrameCryptorsOf(String identity, String sid) async {
    for (final key in _frameCryptors.keys.toList()) {
      if (key.keys.first == identity && key.values.first == sid) {
        final frameCryptor = _frameCryptors.remove(key);
        if (frameCryptor != null) await _releaseFrameCryptor(frameCryptor);
      }
    }
  }

  /// Takes the decryptors of the unsubscribed track [sid] of [identity] out
  /// of use: they report nothing more and are released with the peer
  /// connections (right away when there are none).
  Future<void> _retireFrameCryptorsOf(String identity, String sid) async {
    for (final key in _frameCryptors.keys.toList()) {
      if (key.keys.first == identity && key.values.first == sid) {
        final frameCryptor = _frameCryptors.remove(key);
        if (frameCryptor == null) continue;
        frameCryptor.onFrameCryptorStateChanged = null;
        _retiredFrameCryptors.add(frameCryptor);
      }
    }
    final room = _room;
    if (room != null && !_hasPeerConnections(room.engine)) {
      final retired = _retiredFrameCryptors.toList();
      _retiredFrameCryptors.clear();
      await _releaseFrameCryptors(retired);
    }
  }

  /// Drops the results of local publications that are no longer their
  /// participant's. Their encryptors stay: such a publication may still be on
  /// its sender (removePublishedTrack() takes it out of the participant before
  /// it removes the track), its encryptor goes once the track is cut.
  void _dropWithdrawnResults() {
    _localTrackResults.removeWhere((publication, _) => !_isPublished(publication));
  }

  /// Disposes [frameCryptor], which also stops it on the native side: only
  /// for an encryptor whose track can no longer carry media, or that was never
  /// enabled. It is not disabled first, that would only open the same window.
  Future<void> _releaseFrameCryptor(FrameCryptor frameCryptor) async {
    frameCryptor.onFrameCryptorStateChanged = null;
    try {
      await frameCryptor.dispose();
    } catch (error) {
      logger.warning('failed to dispose frame cryptor: $error');
    }
  }

  Future<FrameCryptor> _addRtpReceiver({
    required RTCRtpReceiver receiver,
    required String identity,
    required String sid,
  }) async {
    final frameCryptor = await _frameCryptorFactory.createFrameCryptorForRtpReceiver(
      participantId: identity,
      receiver: receiver,
      algorithm: _algorithm,
      keyProvider: _keyProvider.keyProvider,
    );
    _frameCryptors[{identity: sid}] = frameCryptor;
    await frameCryptor.setEnabled(_enabled);
    logger.info('_addRtpReceiver, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
    await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
    return frameCryptor;
  }

  /// Enable/Disable frame crypto for the sender and receiver.
  /// @param enabled true to enable, false to disable
  /// if false, the frame cryptor will pass through frames and
  /// without encryption/decryption
  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    for (var frameCryptor in _frameCryptors.entries.toList()) {
      await frameCryptor.value.setEnabled(enabled);
    }
  }

  /// Sets the key index for the encryptors of the participant.
  /// @param keyIndex the key index to set
  /// @param participantIdentity the identity of the participant,
  /// if null, use local participant.
  Future<void> setKeyIndex(int keyIndex, {String? participantIdentity}) async {
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        await item.value.setKeyIndex(keyIndex);
      }
    }
  }

  /// Get the key index for the encryptors of the participant.
  /// @param identity the identity of the participant,
  /// if null, use local participant.
  /// @return the key index and -1 if not found
  Future<int> getKeyIndex(String? participantIdentity) async {
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        return await item.value.keyIndex;
      }
    }
    return -1;
  }

  E2EEState _e2eeStateFromFrameCryptoState(FrameCryptorState state) {
    switch (state) {
      case FrameCryptorState.FrameCryptorStateNew:
        return E2EEState.kNew;
      case FrameCryptorState.FrameCryptorStateOk:
        return E2EEState.kOk;
      case FrameCryptorState.FrameCryptorStateMissingKey:
        return E2EEState.kMissingKey;
      case FrameCryptorState.FrameCryptorStateEncryptionFailed:
        return E2EEState.kEncryptionFailed;
      case FrameCryptorState.FrameCryptorStateDecryptionFailed:
        return E2EEState.kDecryptionFailed;
      case FrameCryptorState.FrameCryptorStateInternalError:
        return E2EEState.kInternalError;
      case FrameCryptorState.FrameCryptorStateKeyRatcheted:
        return E2EEState.kKeyRatcheted;
    }
  }

  bool get isDataChannelEncryptionEnabled => _enabled && _encryptionEnabled;

  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async {
    if (_dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    try {
      final decryptedData = await _dataPacketCryptor!.decrypt(
        participantId: participantIdentity,
        encryptedPacket: EncryptedPacket(data: data, keyIndex: keyIndex, iv: iv),
      );
      return decryptedData;
    } catch (e) {
      logger.warning('handleEncryptedData error: $e');
      return null;
    }
  }

  Future<EncryptedPacket> encryptData({required Uint8List data}) async {
    final participantId = _room?.localParticipant?.identity;
    if (participantId == null || _dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    return await _dataPacketCryptor!.encrypt(
      participantId: participantId,
      keyIndex: _keyProvider.getLatestIndex(participantId),
      data: data,
    );
  }
}
