import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart' as cryptography;
import 'package:enough_mail_plus/mime.dart' show MimeMessage;
import 'package:http/http.dart' as http;
import 'package:ndk/domain_layer/entities/nip_65.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/helpers/relay_helper.dart';
import 'package:ndk/shared/nips/nip09/deletion.dart';

import 'cipher/cipher.dart';
import 'cipher/field.dart';
import 'defaults.dart';
import 'html_text.dart';
import 'item.dart';
import 'mail_bridge.dart';
import 'nostr_key.dart';
import 'relay_list.dart';
import 'server_list.dart';
import 'vanish.dart';

/// A new mailbox at [bridge]: the nsec of a key made for it alone, for a
/// hidden field of the item, and its address, that key's npub at [bridge].
/// The key comes from [signerFactory], the one the app gives ndk.
({String key, String address}) generateMailbox(
  String bridge, {
  required LocalEventSignerFactory signerFactory,
}) {
  final (:nsec, :npub) = generateNostrKey(signerFactory: signerFactory);
  return (key: nsec, address: '$npub@$bridge');
}

/// The mailboxes [cipher] holds: each nsec of a hidden field whose address,
/// its npub at a bridge, is the username, a field or the identity's email.
List<({String key, String address})> mailboxesOf(
  Cipher cipher, {
  required LocalEventSignerFactory signerFactory,
}) {
  final values = [
    ?cipher.login?.username,
    ?cipher.identity?.email,
    for (final field in cipher.fields) ?field.value,
  ].map((value) => value.trim());
  final mailboxes = <({String key, String address})>[];
  for (final field in cipher.fields) {
    final key = field.value?.trim();
    if (field.type != FieldType.hidden || key == null) continue;
    final npub = _npubOf(key, signerFactory);
    if (npub == null) continue;
    for (final address in values) {
      if (address.startsWith('$npub@') &&
          parseMailBridge(address.substring(npub.length + 1)) != null) {
        mailboxes.add((key: key, address: address));
        break;
      }
    }
  }
  return mailboxes;
}

/// The keys of the mailboxes [items] hold, see [mailboxesOf].
Set<String> mailboxKeysOf(
  Iterable<Item> items, {
  required LocalEventSignerFactory signerFactory,
}) => {
  for (final item in items)
    for (final (:key, address: _) in mailboxesOf(
      item.cipher,
      signerFactory: signerFactory,
    ))
      key,
};

String? _npubOf(String key, LocalEventSignerFactory signerFactory) {
  if (!key.startsWith('nsec1')) return null;
  try {
    return Nip19.encodePubKey(signerFactory.derivePublicKey(Nip19.decode(key)));
  } catch (_) {
    return null;
  }
}

/// Publishes the lists of the mailbox of [key], an nsec, signed by that key: a
/// NIP-65 list of [relays], to them and to [indexers], then to [relays] a
/// `kind:10050` list of [inboxRelays], the relays its emails arrive on, and a
/// `kind:10063` list of [blossomServers], where its large emails arrive. A
/// bridge finds the first on the indexers, then the others.
///
/// Local first, as a vault: done once the lists are saved in the ndk cache,
/// which then sends them in the background. [pushMailboxes] sends them again
/// to the relays out of reach.
Future<void> publishMailboxLists(
  Ndk ndk,
  String key, {
  required List<String> relays,
  required List<String> inboxRelays,
  required List<String> blossomServers,
  List<String> indexers = defaultIndexerRelays,
}) async {
  final signer = ndk.config.eventSignerFactory.create(
    privateKey: Nip19.decode(key),
  );
  final relayList = await signRelayList(
    RelayList(
      public: {for (final relay in relays) relay: ReadWriteMarker.readWrite},
    ),
    signer,
  );
  final inboxList = await signer.sign(
    Nip01Event(
      pubKey: signer.getPublicKey(),
      kind: _inboxRelaysKind,
      tags: [
        for (final relay in inboxRelays) ['relay', relay],
      ],
      content: '',
    ),
  );
  final serverList = await signServerList(
    ServerList(public: blossomServers),
    signer,
  );
  final account = _accountOf(signer);
  for (final (event, to) in [
    (relayList, {...relays, ...indexers}),
    (inboxList, relays),
    (serverList, relays),
  ]) {
    await ndk.config.cache.saveEvent(event);
    await ndk.broadcast
        .broadcast(
          nostrEvent: event,
          specificRelays: to,
          timeout: Duration.zero,
          saveToCache: false,
          // Without it, a relay asking for AUTH would see the logged account.
          auth: AuthPolicy.allow(account),
        )
        .broadcastDoneFuture;
  }
}

/// Sends again what the mailboxes of [items] published or deleted and a relay
/// did not accept yet. Returns once the relays answered.
///
/// To call at each start, once the items are read: ndk no longer has the keys
/// of the mailboxes then, and holds back what it was sending for them.
Future<void> pushMailboxes(Ndk ndk, Iterable<Item> items) async {
  final unsent = <(Nip01Event, List<String>)>[];
  for (final EventDeliverySnapshot(:event, :relayTargets)
      in await ndk.broadcast.loadPendingDeliveries()) {
    // The changes of the vaults, which ndk has the keys of.
    if (event == null ||
        event.kind == GiftWrap.kGiftWrapEventkind ||
        ndk.accounts.accounts.containsKey(event.pubKey)) {
      continue;
    }
    final relays = [
      for (final RelayDeliveryTarget(:relayUrl, :state) in relayTargets)
        if (state != RelayDeliveryState.acked &&
            state != RelayDeliveryState.permanentFailure)
          relayUrl,
    ];
    if (relays.isEmpty || await _isReplaced(ndk, event)) continue;
    unsent.add((event, relays));
  }
  if (unsent.isEmpty) return;
  final signerFactory = ndk.config.eventSignerFactory;
  final signers = [
    for (final key in mailboxKeysOf(items, signerFactory: signerFactory))
      signerFactory.create(privateKey: Nip19.decode(key)),
  ];
  final accounts = {
    for (final signer in signers) signer.getPublicKey(): _accountOf(signer),
  };
  await Future.wait([
    for (final (event, relays) in unsent)
      if (accounts[event.pubKey] case final account?)
        ndk.broadcast
            .broadcast(
              nostrEvent: event,
              specificRelays: relays,
              saveToCache: false,
              auth: AuthPolicy.allow(account),
            )
            .broadcastDoneFuture,
  ]);
}

/// Whether [event] is a list a newer one replaced.
Future<bool> _isReplaced(Ndk ndk, Nip01Event event) async {
  if (!_listKinds.contains(event.kind)) return false;
  final newest = await ndk.config.cache.loadEvents(
    pubKeys: [event.pubKey],
    kinds: [event.kind],
    limit: 1,
  );
  return newest.firstOrNull?.id != event.id;
}

/// Deletes the mailbox of [key], an nsec, for good, see [Mailbox.deleteAll].
Future<Map<String, LeftOutRelay>> deleteMailbox(
  Ndk ndk,
  String key, {
  List<String> indexers = defaultIndexerRelays,
  void Function(VanishProgress progress)? onProgress,
}) async {
  final signer = ndk.config.eventSignerFactory.create(
    privateKey: Nip19.decode(key),
  );
  try {
    return await Mailbox(
      ndk: ndk,
      signer: signer,
      indexers: indexers,
    ).deleteAll(onProgress: onProgress);
  } finally {
    await signer.dispose();
  }
}

Account _accountOf(EventSigner signer) => Account(
  type: AccountType.privateKey,
  pubkey: signer.getPublicKey(),
  signer: signer,
);

const _inboxRelaysKind = 10050;
const _blossomServersKind = 10063;
const _listKinds = [Nip65.kKind, _inboxRelaysKind, _blossomServersKind];
const _emailKind = 1301;
const _privateMessageKind = 14;

/// Bounds what a sender can have a device hold in memory.
const _maxLargeEmailSize = 50 << 20;

final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// The inbox of a mailbox: the emails (nostr-mail, kind 1301) and the private
/// messages (NIP-17, kind 14) gift wrapped to the key of [signer], on the
/// relays of its NIP-65 and `kind:10050` lists.
///
/// [signer] opens them at each read, without a prompt when it is the local key
/// of the item: nothing decrypted is stored.
class Mailbox {
  Mailbox({
    required this.ndk,
    required this.signer,
    this.indexers = defaultIndexerRelays,
    this.blossomServers = defaultMailboxBlossomServers,
  });

  final Ndk ndk;
  final EventSigner signer;

  /// Where [fetchRelays] looks for the NIP-65 list.
  final List<String> indexers;

  /// Where [download] looks for a large email, after the servers the mailbox
  /// lists.
  final List<String> blossomServers;

  /// By gift wrap id, null for one that holds no message. Kept in memory only,
  /// for a new gift wrap not to open all the others again.
  final _opened = <String, MailMessage?>{};

  /// The relays of the mailbox's NIP-65 and `kind:10050` lists in the ndk
  /// cache, see [fetchRelays] to fill it.
  Future<List<String>> relays() async {
    final lists = await ndk.config.cache.loadEvents(
      pubKeys: [signer.getPublicKey()],
      kinds: [Nip65.kKind, _inboxRelaysKind],
    );
    return {
      for (final list in lists)
        for (final url in list.getTags(
          list.kind == Nip65.kKind ? 'r' : 'relay',
        ))
          ?cleanRelayUrl(url),
    }.toList();
  }

  /// Fetches the mailbox's relay lists into the ndk cache, the NIP-65 one from
  /// [indexers] and the relays known, then the `kind:10050` one from the
  /// relays of the first, and returns [relays].
  Future<List<String>> fetchRelays() async {
    for (final (kind, extra) in [
      (Nip65.kKind, indexers),
      (_inboxRelaysKind, const <String>[]),
    ]) {
      await _query(Filter(kinds: [kind], authors: [signer.getPublicKey()]), {
        ...extra,
        ...await relays(),
      }, auth: AuthPolicy.allow(_account));
    }
    return relays();
  }

  /// Fetches the latest [limit] gift wraps of the mailbox from [relays] into
  /// the ndk cache, with the deletions another device asked for. Opening an
  /// inbox is to read the latest ones.
  Future<void> fetch({int limit = 100}) async {
    final relays = await this.relays();
    final auth = AuthPolicy.require(_account);
    await Future.wait([
      _query(_wraps..limit = limit, relays, auth: auth),
      _query(_deletions..limit = limit, relays, auth: auth),
    ]);
  }

  /// Holds a subscription open on [relays] for the gift wraps that arrive from
  /// now on, and saves them in the ndk cache. An event comes out of the stream
  /// once saved, for [messages] to see it. Subscribe before [fetch], for
  /// nothing to arrive in between.
  Stream<Nip01Event> subscribe() => _live.stream;

  late final _live = StreamController<Nip01Event>.broadcast(
    onListen: () => unawaited(_openLive()),
    onCancel: _closeLive,
  );

  (String, StreamSubscription<Nip01Event>)? _liveRequest;

  /// Tells an opening that a close came while it read the relays.
  var _liveGeneration = 0;

  Future<void> _openLive() async {
    final generation = ++_liveGeneration;
    final relays = await this.relays();
    if (generation != _liveGeneration || relays.isEmpty) return;
    final response = ndk.requests.subscription(
      // A limit holds for stored events only, while a `since` would also drop
      // the new gift wraps, which are backdated.
      filter: _wraps..limit = 0,
      explicitRelays: relays,
      cacheWrite: true,
      auth: AuthPolicy.require(_account),
    );
    _liveRequest = (
      response.requestId,
      response.stream.listen(_live.add, onError: _live.addError),
    );
  }

  void _closeLive() {
    _liveGeneration++;
    if (_liveRequest case (final requestId, final listener)) {
      unawaited(listener.cancel());
      unawaited(ndk.requests.closeSubscription(requestId));
    }
    _liveRequest = null;
  }

  /// The emails and private messages of the gift wraps in the ndk cache, the
  /// newest first. Leaves out a gift wrap that does not open, holds anything
  /// else, or was [delete]d.
  Future<List<MailMessage>> messages() async {
    final deleted = {
      for (final request in await ndk.config.cache.loadEvents(
        pubKeys: [signer.getPublicKey()],
        kinds: [Deletion.kKind],
      ))
        ...request.getTags('e'),
    };
    final wraps = [
      for (final wrap in await ndk.config.cache.loadEvents(
        kinds: [GiftWrap.kGiftWrapEventkind],
        tags: {
          'p': [signer.getPublicKey()],
        },
      ))
        if (!deleted.contains(wrap.id)) wrap,
    ];
    await Future.wait([
      for (final wrap in wraps)
        if (!_opened.containsKey(wrap.id))
          _open(wrap).then((message) => _opened[wrap.id] = message),
    ]);
    return [for (final wrap in wraps) ?_opened[wrap.id]]
      ..sort((a, b) => b.date.compareTo(a.date));
  }

  /// [email] with its [Email.text], downloaded when it was too large for a
  /// gift wrap (nostr-mail Blossom): from the servers the mailbox lists, where
  /// its sender puts it, then [blossomServers]. Nothing is stored.
  ///
  /// Never asks a server or a relay its sender lists: anyone can send an email,
  /// and would learn when it is opened, and from which IP address.
  ///
  /// Throws an [EmailDownloadException] when no server gives it, or when it is
  /// over 50 MiB.
  Future<Email> download(Email email) async {
    final blob = email._blob;
    if (blob == null) return email;
    final client = http.Client();
    try {
      for (final server in {
        ...await _listedBlossomServers(),
        ...blossomServers,
      }) {
        final Uint8List? data;
        try {
          data = await _downloadBlob(client, server, blob.hash);
        } catch (_) {
          continue;
        }
        if (data == null) continue;
        final mime = utf8.decode(await _decryptBlob(data, blob));
        return Email._parse(email.wrapId, email.pubkey, email.date, mime);
      }
    } finally {
      client.close();
    }
    throw EmailDownloadException(blob.hash);
  }

  /// Deletes [message]: asks [relays] to delete its gift wrap, which the
  /// mailbox key may do although a random key signed it (NIP-59), and drops it
  /// from the ndk cache. The request waits in ndk's pending deliveries for the
  /// relays that do not answer yet, and for [pushMailboxes] after a restart.
  Future<void> delete(MailMessage message) async {
    final request = await signer.sign(
      Nip01Event(
        pubKey: signer.getPublicKey(),
        kind: Deletion.kKind,
        tags: [
          ['e', message.wrapId],
          ['k', '${GiftWrap.kGiftWrapEventkind}'],
        ],
        content: '',
      ),
    );
    await ndk.config.cache.saveEvent(request);
    await ndk.config.cache.removeEvents(ids: [message.wrapId]);
    _opened.remove(message.wrapId);
    final relays = await this.relays();
    if (relays.isEmpty) return;
    await ndk.broadcast
        .broadcast(
          nostrEvent: request,
          specificRelays: relays,
          timeout: Duration.zero,
          saveToCache: false,
          auth: AuthPolicy.allow(_account),
        )
        .broadcastDoneFuture;
  }

  /// Deletes the mailbox for good: asks every relay to delete its messages
  /// and its lists (NIP-62, NIP-59), from the relays [fetchRelays] finds, and
  /// gives [indexers] an empty NIP-65 list.
  ///
  /// [onProgress] gets where the request stands on each relay once it is
  /// sent, then at each answer. Drops its messages from the ndk cache, and
  /// returns once the relays answered, with those that did not accept and why.
  Future<Map<String, LeftOutRelay>> deleteAll({
    void Function(VanishProgress progress)? onProgress,
  }) async {
    final leftOut = await requestToVanish(
      ndk,
      signer,
      relays: await fetchRelays(),
      indexers: indexers,
      auth: AuthPolicy.allow(_account),
      onProgress: onProgress,
    );
    await ndk.config.cache.removeEvents(
      kinds: [GiftWrap.kGiftWrapEventkind],
      tags: {
        'p': [signer.getPublicKey()],
      },
    );
    await ndk.config.cache.removeEvents(
      pubKeys: [signer.getPublicKey()],
      kinds: [Deletion.kKind],
    );
    _opened.clear();
    return leftOut;
  }

  Filter get _wraps => Filter(
    kinds: [GiftWrap.kGiftWrapEventkind],
    pTags: [signer.getPublicKey()],
  );

  Filter get _deletions =>
      Filter(kinds: [Deletion.kKind], authors: [signer.getPublicKey()]);

  Account get _account => _accountOf(signer);

  Future<void> _query(
    Filter filter,
    Iterable<String> relays, {
    required AuthPolicy auth,
  }) async {
    // Without explicit relays, ndk would ask its bootstrap relays.
    if (relays.isEmpty) return;
    await ndk.requests
        .query(
          filter: filter,
          explicitRelays: relays,
          // The cache could stand in for what the relays hold.
          cacheRead: false,
          auth: auth,
        )
        .future;
  }

  /// The Blossom servers the mailbox lists, found as anyone's: its NIP-65 list
  /// on [indexers], then its server list on the relays it writes to.
  Future<List<String>> _listedBlossomServers() async {
    final pubkey = signer.getPublicKey();
    const auth = AuthPolicy.never();
    await _query(
      Filter(kinds: [Nip65.kKind], authors: [pubkey]),
      indexers,
      auth: auth,
    );
    final relayLists = await ndk.config.cache.loadEvents(
      pubKeys: [pubkey],
      kinds: [Nip65.kKind],
    );
    final writeRelays = {
      for (final list in relayLists)
        ...Nip65.fromEvent(list).relays.entries
            .where((relay) => relay.value.isWrite)
            .map((relay) => relay.key),
    };
    await _query(
      Filter(kinds: [_blossomServersKind], authors: [pubkey]),
      writeRelays,
      auth: auth,
    );
    final serverLists = await ndk.config.cache.loadEvents(
      pubKeys: [pubkey],
      kinds: [_blossomServersKind],
    );
    return [for (final list in serverLists) ...list.getTags('server')];
  }

  Future<MailMessage?> _open(Nip01Event wrap) async {
    try {
      final seal = await _decrypt(wrap);
      if (seal.kind != GiftWrap.kSealEventKind ||
          !await ndk.config.eventVerifier.verify(seal)) {
        return null;
      }
      final rumor = await _decrypt(seal);
      // Only the seal's signature tells who sent it (NIP-17).
      if (rumor.pubKey != seal.pubKey) return null;
      final date = DateTime.fromMillisecondsSinceEpoch(rumor.createdAt * 1000);
      return switch (rumor.kind) {
        _emailKind => Email._fromRumor(wrap.id, rumor, date),
        _privateMessageKind => DirectMessage._(
          wrapId: wrap.id,
          pubkey: rumor.pubKey,
          date: date,
          text: rumor.content,
        ),
        _ => null,
      };
    } catch (_) {
      // Anyone can send a gift wrap to the mailbox.
      return null;
    }
  }

  Future<Nip01Event> _decrypt(Nip01Event event) async {
    final json = await signer.decryptNip44(
      ciphertext: event.content,
      senderPubKey: event.pubKey,
    );
    return Nip01EventModel.fromJson(jsonDecode(json!));
  }
}

/// A message of a [Mailbox].
sealed class MailMessage {
  const MailMessage({
    required this.wrapId,
    required this.pubkey,
    required this.date,
  });

  /// The gift wrap it came in, the one relays hold.
  final String wrapId;

  /// Who sealed it: the sender of a private message, the bridge of an email
  /// from outside Nostr.
  final String pubkey;

  final DateTime date;
}

/// An email, from nostr-mail's kind 1301.
final class Email extends MailMessage {
  const Email._({
    required super.wrapId,
    required super.pubkey,
    required super.date,
    required this.from,
    this.fromName,
    required this.subject,
    required this.text,
    required this.mime,
    this._blob,
  });

  factory Email._fromRumor(String wrapId, Nip01Event rumor, DateTime date) {
    final hash = rumor.getFirstTag('x');
    if (rumor.content.isNotEmpty || hash == null) {
      return Email._parse(wrapId, rumor.pubKey, date, rumor.content);
    }
    final key = rumor.getFirstTag('decryption-key');
    final nonce = rumor.getFirstTag('decryption-nonce');
    if (!_sha256Hex.hasMatch(hash) || key == null || nonce == null) {
      throw const FormatException('Not the reference of a large email');
    }
    return Email._(
      wrapId: wrapId,
      pubkey: rumor.pubKey,
      date: date,
      from: rumor.getFirstTag('mail-from') ?? rumor.getFirstTag('from') ?? '',
      subject: rumor.getFirstTag('subject') ?? '',
      text: null,
      mime: null,
      blob: (hash: hash, key: key, nonce: nonce),
    );
  }

  factory Email._parse(
    String wrapId,
    String pubkey,
    DateTime date,
    String mime,
  ) {
    final message = MimeMessage.parseFromText(mime);
    final sender = message.from?.firstOrNull;
    final html = message.decodeTextHtmlPart();
    final text =
        message.decodeTextPlainPart() ?? (html == null ? '' : htmlToText(html));
    return Email._(
      wrapId: wrapId,
      pubkey: pubkey,
      date: date,
      from: sender?.email ?? '',
      fromName: sender?.hasPersonalName ?? false ? sender!.personalName : null,
      subject: message.decodeSubject() ?? '',
      text: text.replaceAll('\r\n', '\n').trim(),
      mime: mime,
    );
  }

  /// The sender's address.
  final String from;

  /// The sender's name, when the email gives one.
  final String? fromName;

  final String subject;

  /// Plain text, an HTML email's included. Null for an email too large for a
  /// gift wrap until [Mailbox.download].
  final String? text;

  /// The whole message (RFC 5322), its HTML and attachments included, as a
  /// `.eml` file holds it. Null like [text] until [Mailbox.download].
  final String? mime;

  final ({String hash, String key, String nonce})? _blob;
}

/// A private message, NIP-17's kind 14.
final class DirectMessage extends MailMessage {
  const DirectMessage._({
    required super.wrapId,
    required super.pubkey,
    required super.date,
    required this.text,
  });

  final String text;
}

/// What [Mailbox.download] throws when no Blossom server gives a large email.
class EmailDownloadException implements Exception {
  const EmailDownloadException(this.hash);

  /// The SHA-256 of the encrypted email.
  final String hash;

  @override
  String toString() =>
      'EmailDownloadException: no Blossom server gives the email $hash';
}

/// The blob [hash] of [server], or null when it does not have it, or sends more
/// than [_maxLargeEmailSize].
Future<Uint8List?> _downloadBlob(
  http.Client client,
  String server,
  String hash,
) async {
  final response = await client.send(
    http.Request('GET', Uri.parse('$server/$hash')),
  );
  if (response.statusCode != 200 ||
      (response.contentLength ?? 0) > _maxLargeEmailSize) {
    await response.stream.listen(null).cancel();
    return null;
  }
  final data = BytesBuilder(copy: false);
  await for (final chunk in response.stream) {
    if (data.length + chunk.length > _maxLargeEmailSize) return null;
    data.add(chunk);
  }
  final bytes = data.takeBytes();
  return sha256.convert(bytes).toString() == hash ? bytes : null;
}

Future<List<int>> _decryptBlob(
  Uint8List data,
  ({String hash, String key, String nonce}) blob,
) {
  final aes = cryptography.AesGcm.with256bits();
  final macLength = aes.macAlgorithm.macLength;
  return aes.decrypt(
    cryptography.SecretBox(
      data.sublist(0, data.length - macLength),
      nonce: base64Decode(blob.nonce),
      mac: cryptography.Mac(data.sublist(data.length - macLength)),
    ),
    secretKey: cryptography.SecretKey(base64Decode(blob.key)),
  );
}
