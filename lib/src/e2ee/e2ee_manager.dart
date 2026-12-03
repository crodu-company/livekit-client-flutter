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

import '../core/room.dart';
import '../events.dart';
import '../extensions.dart';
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

  // The encryptor once it is in E2EEManager._frameCryptors, under this key.
  Map<String, String>? _key;
  FrameCryptor? _frameCryptor;

  /// The last state reported by the encryptor. Null until the encryptor is
  /// set up and has reported a state.
  E2EEState? get state => _ready ? _state : null;

  /// Why the encryptor could not be created, if it could not.
  Object? get error => _error;
}

class E2EEManager {
  Room? _room;
  final Map<Map<String, String>, FrameCryptor> _frameCryptors = {};
  final Map<LocalTrackPublication, LocalTrackE2EEResult> _localTrackResults = Map.identity();
  final BaseKeyProvider _keyProvider;
  final FrameCryptorFactory _frameCryptorFactory;
  final Algorithm _algorithm = Algorithm.kAesGcm;
  DataPacketCryptor? _dataPacketCryptor;
  bool _enabled = true;
  bool _encryptionEnabled = false;
  EventsListener<RoomEvent>? _listener;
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
  /// session (a full reconnect, the room closing).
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
          await _releaseWithdrawnResults();
        })
        ..on<LocalTrackUnpublishedEvent>((event) async {
          _localTrackResults.remove(event.publication);
          await _releaseFrameCryptorsOf(event.participant.identity, event.publication.sid);
          await _releaseWithdrawnResults();
        })
        ..on<RoomReconnectedEvent>((_) async {
          // a full reconnect may not have published every track again
          await _releaseWithdrawnResults();
        })
        ..on<RoomReconnectingEvent>((_) async {
          // A full reconnect replaces every sender and receiver: their
          // encryptors go now, whether or not republishing succeeds.
          await _releaseAll();
        })
        ..on<RoomDisconnectedEvent>((_) async {
          // nothing set up for the session outlives it, whatever the
          // publications still say
          await _releaseAll();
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
          await _releaseFrameCryptorsOf(event.participant.identity, event.publication.sid);
        });
      room.onDispose(() async {
        if (identical(_room, room)) await _releaseAll();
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

  Future<void> _cleanUp() async {
    await _listener?.cancelAll();
    await _listener?.dispose();
    _listener = null;
    await _releaseAll();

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
      dropResult();
      await _releaseFrameCryptor(frameCryptor);
      return;
    }
    final key = {identity: publication.sid};
    _frameCryptors[key] = frameCryptor;
    result._key = key;
    result._frameCryptor = frameCryptor;

    try {
      await frameCryptor.setEnabled(_enabled);
      logger.info('_addLocalTrackSender, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
      await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
      if (kIsWeb && publication.track!.codec != null) {
        await frameCryptor.updateCodec(publication.track!.codec!);
      }
    } catch (error) {
      logger.warning('_addLocalTrackSender: failed to set up frame cryptor: $error');
      dropResult();
      await _withdrawFrameCryptor(key, frameCryptor);
      return;
    }

    if (!isCurrent()) {
      // Withdrawn during the setup. Whoever removes the encryptor from
      // _frameCryptors releases it, the unpublish handler may already have.
      dropResult();
      await _withdrawFrameCryptor(key, frameCryptor);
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

  /// Releases every encryptor and drops every local result. They are taken out
  /// of the map before they are released: a setup still running finds nothing
  /// to release and releases its own.
  Future<void> _releaseAll() async {
    _localTrackResults.clear();
    final frameCryptors = _frameCryptors.values.toList();
    _frameCryptors.clear();
    for (final frameCryptor in frameCryptors) {
      await _releaseFrameCryptor(frameCryptor);
    }
  }

  /// Releases the encryptors of the track [sid] of [identity].
  Future<void> _releaseFrameCryptorsOf(String identity, String sid) async {
    for (final key in _frameCryptors.keys.toList()) {
      if (key.keys.first == identity && key.values.first == sid) {
        final frameCryptor = _frameCryptors.remove(key);
        if (frameCryptor != null) await _releaseFrameCryptor(frameCryptor);
      }
    }
  }

  /// Drops the results of local publications that are no longer their
  /// participant's and releases their encryptors. A setup still running for
  /// one of them releases its own.
  Future<void> _releaseWithdrawnResults() async {
    for (final entry in _localTrackResults.entries.toList()) {
      if (_isPublished(entry.key)) continue;
      _localTrackResults.remove(entry.key);
      final key = entry.value._key;
      final frameCryptor = entry.value._frameCryptor;
      if (key != null && frameCryptor != null) await _withdrawFrameCryptor(key, frameCryptor);
    }
  }

  /// Releases [frameCryptor] if it is still in _frameCryptors under [key]:
  /// whoever takes an encryptor out of the map releases it, once.
  Future<void> _withdrawFrameCryptor(Map<String, String> key, FrameCryptor frameCryptor) async {
    if (!identical(_frameCryptors[key], frameCryptor)) return;
    _frameCryptors.remove(key);
    await _releaseFrameCryptor(frameCryptor);
  }

  /// Disables and disposes [frameCryptor]; it is disposed even when
  /// disabling it fails.
  Future<void> _releaseFrameCryptor(FrameCryptor frameCryptor) async {
    frameCryptor.onFrameCryptorStateChanged = null;
    try {
      await frameCryptor.setEnabled(false);
    } catch (error) {
      logger.warning('failed to disable frame cryptor: $error');
    }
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
