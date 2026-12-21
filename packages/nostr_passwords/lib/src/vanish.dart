import 'dart:math';

import 'package:ndk/domain_layer/entities/broadcast_state.dart'
    show RelayBroadcastResponse;
import 'package:ndk/domain_layer/entities/nip_65.dart';
import 'package:ndk/ndk.dart';

import 'relay_list.dart';

/// NIP-62's request to vanish.
const vanishKind = 62;

/// Why a relay did not accept a request to vanish, and whether it [refused] or
/// was out of reach, for ndk to ask it again.
typedef LeftOutRelay = ({String reason, bool refused});

/// Where a request to vanish stands on a relay, see [VanishProgress].
enum VanishStatus {
  /// The relay has yet to answer.
  waiting,

  /// The relay refused the request.
  refused,

  /// The relay could not be reached or did not answer in time. ndk asks it
  /// again later.
  outOfReach,

  /// The relay accepted the request.
  accepted,
}

/// Where a request to vanish stands on each relay it goes to, with why for a
/// relay that did not accept it.
typedef VanishProgress = Map<String, ({VanishStatus status, String reason})>;

/// Asks every relay to delete the events of [signer] and the gift wraps sent
/// to it (NIP-62, NIP-59): a request for all relays, sent to [relays]. The
/// [indexers], which take a NIP-65 list only, get an empty one in place of the
/// one they hold.
///
/// Both are saved in the ndk cache first. [onProgress] gets where they stand
/// on each relay once they are sent, then at each answer. Returns once the
/// relays answered, with those that did not accept and why. ndk keeps sending
/// to those out of reach, without [auth] after a restart: the key is meant to
/// be gone by then.
Future<Map<String, LeftOutRelay>> requestToVanish(
  Ndk ndk,
  EventSigner signer, {
  required Iterable<String> relays,
  required Iterable<String> indexers,
  required AuthPolicy auth,
  void Function(VanishProgress progress)? onProgress,
}) async {
  final pubkey = signer.getPublicKey();
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final request = await signer.sign(
    Nip01Event(
      pubKey: pubkey,
      kind: vanishKind,
      tags: [
        ['relay', 'ALL_RELAYS'],
      ],
      content: '',
      // Relays delete what is older than the request.
      createdAt: now,
    ),
  );
  final previous = (await ndk.config.cache.loadEvents(
    kinds: [Nip65.kKind],
    pubKeys: [pubkey],
  )).firstOrNull;
  final emptyList = await signRelayList(
    const RelayList(),
    signer,
    createdAt: max(now, (previous?.createdAt ?? 0) + 1),
  );
  const waiting = (status: VanishStatus.waiting, reason: '');
  final requested = {for (final relay in relays) relay: waiting};
  final emptied = {for (final relay in indexers) relay: waiting};
  VanishProgress progress() => {
    for (final relay in {...requested.keys, ...emptied.keys})
      relay: [?requested[relay], ?emptied[relay]].reduce(
        // A relay sent both shows the status declared first.
        (a, b) => a.status.index <= b.status.index ? a : b,
      ),
  };

  Future<void> send(Nip01Event event, VanishProgress states) async {
    // Without explicit relays, ndk would send to its bootstrap relays.
    if (states.isEmpty) return;
    final cache = ndk.config.cache;
    await cache.saveEvent(event);
    final broadcast = ndk.broadcast.broadcast(
      nostrEvent: event,
      specificRelays: states.keys.toList(),
      saveToCache: false,
      auth: auth,
    );
    final answers = broadcast.broadcastDone.listen((responses) {
      for (final response in responses) {
        states[response.relayUrl] = _stateOf(response);
      }
      onProgress?.call(progress());
    });
    final responses = await broadcast.broadcastDoneFuture;
    await answers.cancel();
    for (final response in responses) {
      states[response.relayUrl] = _stateOf(response);
    }
    states.updateAll(
      (_, state) => state.status == VanishStatus.waiting
          ? (status: VanishStatus.outOfReach, reason: 'no answer')
          : state,
    );
    // ndk would otherwise wait for the key of [auth] after a restart.
    await cache.saveRelayDeliveryTargets([
      for (final target in await cache.loadRelayDeliveryTargets(
        eventId: event.id,
      ))
        target.copyWith(authCanonical: const AuthPolicy.never().canonical),
    ]);
  }

  onProgress?.call(progress());
  await Future.wait([send(request, requested), send(emptyList, emptied)]);
  final done = progress();
  onProgress?.call(done);
  return {
    for (final MapEntry(key: relay, value: (:status, :reason)) in done.entries)
      if (status == VanishStatus.refused || status == VanishStatus.outOfReach)
        relay: (reason: reason, refused: status == VanishStatus.refused),
  };
}

({VanishStatus status, String reason}) _stateOf(
  RelayBroadcastResponse response,
) => switch (response) {
  RelayBroadcastResponse(broadcastSuccessful: true) => (
    status: VanishStatus.accepted,
    reason: '',
  ),
  RelayBroadcastResponse(okReceived: true, :final msg) => (
    status: VanishStatus.refused,
    reason: msg,
  ),
  RelayBroadcastResponse(:final msg) when msg.isNotEmpty => (
    status: VanishStatus.outOfReach,
    reason: msg,
  ),
  _ => (status: VanishStatus.waiting, reason: ''),
};
