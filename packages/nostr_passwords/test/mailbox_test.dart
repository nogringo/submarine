import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart' as cryptography;
import 'package:ndk/ndk.dart';
import 'package:nostr_passwords/nostr_passwords.dart';
import 'package:test/test.dart';

import 'mocks/mock_relay.dart';

void main() {
  const signerFactory = Bip340EventSignerFactory();

  test('the address is the npub of the key at the bridge', () {
    final mailbox = generateMailbox('uid.ovh', signerFactory: signerFactory);

    expect(mailbox.key, startsWith('nsec1'));
    final [npub, bridge] = mailbox.address.split('@');
    expect(bridge, 'uid.ovh');
    expect(
      Nip19.decode(npub),
      signerFactory
          .create(privateKey: Nip19.decode(mailbox.key))
          .getPublicKey(),
    );
  });

  test('each mailbox gets a key of its own', () {
    expect(
      generateMailbox('uid.ovh', signerFactory: signerFactory).key,
      isNot(generateMailbox('uid.ovh', signerFactory: signerFactory).key),
    );
  });

  group('mailboxesOf', () {
    final mailbox = generateMailbox('uid.ovh', signerFactory: signerFactory);
    final keyField = Field(
      name: 'Mailbox key',
      value: mailbox.key,
      type: FieldType.hidden,
    );

    List<({String key, String address})> mailboxesIn(Cipher cipher) =>
        mailboxesOf(cipher, signerFactory: signerFactory);

    test('finds the address as the username, a field or the email', () {
      for (final cipher in [
        Cipher(
          type: CipherType.login,
          name: 'Shop',
          login: Login(username: mailbox.address),
          fields: [keyField],
        ),
        Cipher(
          type: CipherType.login,
          name: 'Shop',
          fields: [
            keyField,
            Field(name: 'Email', value: mailbox.address),
          ],
        ),
        Cipher(
          type: CipherType.identity,
          name: 'Me',
          identity: Identity(email: mailbox.address),
          fields: [keyField],
        ),
      ]) {
        expect(mailboxesIn(cipher), [mailbox]);
      }
    });

    test('lists a mailbox once, its address in two places', () {
      final cipher = Cipher(
        type: CipherType.login,
        name: 'Shop',
        login: Login(username: mailbox.address),
        fields: [
          Field(name: 'Email', value: mailbox.address),
          keyField,
        ],
      );

      expect(mailboxesIn(cipher), [mailbox]);
    });

    test('needs both the key, hidden, and its address', () {
      final other = generateMailbox('uid.ovh', signerFactory: signerFactory);
      for (final fields in [
        // The user's own Nostr key.
        [keyField],
        [Field(name: 'npub', value: mailbox.address.split('@')[0]), keyField],
        [Field(name: 'Email', value: mailbox.address)],
        [
          Field(name: 'Mailbox key', value: mailbox.key),
          Field(name: 'Email', value: mailbox.address),
        ],
        [keyField, Field(name: 'Email', value: other.address)],
        [
          keyField,
          Field(name: 'Email', value: '${mailbox.address.split('@')[0]}@'),
        ],
      ]) {
        expect(
          mailboxesIn(
            Cipher(type: CipherType.login, name: 'Shop', fields: fields),
          ),
          isEmpty,
        );
      }
    });

    test('mailboxKeysOf gives the key of each mailbox of the items', () {
      final other = generateMailbox('uid.ovh', signerFactory: signerFactory);
      Item itemWith(({String key, String address}) mailbox) => Item([
        Envelope(
          id: mailbox.address,
          type: 'item',
          rev: 'rev',
          parents: const [],
          modifiedAt: DateTime.utc(2026),
          data: Cipher(
            type: CipherType.login,
            name: 'Shop',
            login: Login(username: mailbox.address),
            fields: [
              Field(
                name: 'Mailbox key',
                value: mailbox.key,
                type: FieldType.hidden,
              ),
            ],
          ).toJson(),
        ),
      ]);

      expect(
        mailboxKeysOf([
          itemWith(mailbox),
          itemWith(other),
          Item([
            Envelope(
              id: 'none',
              type: 'item',
              rev: 'rev',
              parents: const [],
              modifiedAt: DateTime.utc(2026),
              data: Cipher(type: CipherType.secureNote, name: 'Note').toJson(),
            ),
          ]),
        ], signerFactory: signerFactory),
        {mailbox.key, other.key},
      );
    });
  });

  group('publishMailboxLists', () {
    late Ndk ndk;
    late MockRelay relay;
    late MockRelay inbox;
    late MockRelay indexer;

    setUp(() async {
      ndk = Ndk.emptyBootstrapRelaysConfig();
      relay = await _startRelay('mailbox relay');
      inbox = await _startRelay('inbox relay');
      indexer = await _startRelay('indexer');
    });

    tearDown(() => ndk.destroy());

    test('saves its lists, signed by the mailbox key', () async {
      final mailbox = generateMailbox('uid.ovh', signerFactory: signerFactory);
      final pubkey = Nip19.decode(mailbox.address.split('@')[0]);

      await publishMailboxLists(
        ndk,
        mailbox.key,
        relays: [relay.url],
        inboxRelays: [inbox.url],
        blossomServers: ['https://blossom.example.com'],
        indexers: [indexer.url],
      );

      final [relayList] = await ndk.config.cache.loadEvents(
        pubKeys: [pubkey],
        kinds: [10002],
      );
      expect(relayList.tags, [
        ['r', relay.url],
      ]);
      final [inboxList] = await ndk.config.cache.loadEvents(
        pubKeys: [pubkey],
        kinds: [10050],
      );
      expect(inboxList.tags, [
        ['relay', inbox.url],
      ]);
      final [serverList] = await ndk.config.cache.loadEvents(
        pubKeys: [pubkey],
        kinds: [10063],
      );
      expect(serverList.tags, [
        ['server', 'https://blossom.example.com'],
      ]);
      expect(serverList.content, isEmpty);
      for (final event in [relayList, inboxList, serverList]) {
        expect(await Bip340EventVerifier().verify(event), isTrue);
      }
    });

    test('sends the NIP-65 list to the indexers too, and no further', () async {
      final mailbox = generateMailbox('uid.ovh', signerFactory: signerFactory);

      await publishMailboxLists(
        ndk,
        mailbox.key,
        relays: [relay.url],
        inboxRelays: [inbox.url],
        blossomServers: ['https://blossom.example.com'],
        indexers: [indexer.url],
      );

      Set<int> kinds(MockRelay to) => {
        for (final event in to.receivedEvents) event.kind,
      };
      await _until(
        () =>
            kinds(relay).containsAll([10002, 10050, 10063]) &&
            kinds(indexer).contains(10002),
      );
      expect(kinds(indexer), {10002});
      expect(inbox.receivedEvents, isEmpty);
    });
  });

  group('pushMailboxes', () {
    late CacheManager cache;
    late MockRelay relay;
    late ({String key, String address}) mailbox;
    late EventSigner key;
    late Item item;

    setUp(() {
      cache = MemCacheManager();
      relay = MockRelay(name: 'mailbox relay', requireAuthForEvents: true);
      mailbox = generateMailbox('uid.ovh', signerFactory: signerFactory);
      key = signerFactory.create(privateKey: Nip19.decode(mailbox.key));
      item = Item([
        Envelope(
          id: 'shop',
          type: 'item',
          rev: 'shop',
          parents: const [],
          modifiedAt: DateTime.now().toUtc(),
          data: Cipher(
            type: CipherType.login,
            name: 'Shop',
            login: Login(username: mailbox.address),
            fields: [
              Field(
                name: 'Mailbox key',
                value: mailbox.key,
                type: FieldType.hidden,
              ),
            ],
          ).toJson(),
        ),
      ]);
    });

    /// ndk as each start of the app makes it, on the same cache.
    Ndk start() => Ndk(
      NdkConfig(
        eventVerifier: Bip340EventVerifier(),
        cache: cache,
        bootstrapRelays: [],
      ),
    );

    Future<void> publishLists(Ndk ndk) => publishMailboxLists(
      ndk,
      mailbox.key,
      relays: [relay.url],
      inboxRelays: [relay.url],
      blossomServers: const [],
      indexers: const [],
    );

    /// Starts the app again after [offline], its relay now within reach.
    Future<Ndk> restartAfter(Future<void> Function(Ndk ndk) offline) async {
      final before = start();
      await offline(before);
      await before.destroy();
      await relay.startServer();
      addTearDown(relay.stopServer);
      final ndk = start();
      addTearDown(ndk.destroy);
      return ndk;
    }

    test('sends what waited for a relay before a restart', () async {
      final sender = signerFactory.createWithNewKeyPair();
      final wrap = await _giftWrap(
        Nip01Event(
          pubKey: sender.getPublicKey(),
          kind: 14,
          tags: const [],
          content: 'Hello',
        ),
        sender,
        key,
      );
      await cache.saveEvent(wrap);
      final ndk = await restartAfter((ndk) async {
        await publishLists(ndk);
        final inbox = Mailbox(ndk: ndk, signer: key);
        await inbox.delete((await inbox.messages()).single);
      });

      await pushMailboxes(ndk, [item]);

      final received = relay.matchingEvents(
        Filter(authors: [key.getPublicKey()]),
      );
      expect([
        for (final event in received) event.kind,
      ], unorderedEquals([10002, 10050, 10063, 5]));
      expect(received.singleWhere((event) => event.kind == 5).getTags('e'), [
        wrap.id,
      ]);
      expect(await ndk.broadcast.loadPendingDeliveries(), isEmpty);
    });

    test('leaves out a list a newer one replaced', () async {
      final ndk = await restartAfter(publishLists);
      final newer = await signRelayList(
        const RelayList(),
        key,
        createdAt: _now + 10,
      );
      await cache.saveEvent(newer);

      await pushMailboxes(ndk, [item]);

      expect([
        for (final event in relay.matchingEvents(
          Filter(authors: [key.getPublicKey()]),
        ))
          event.kind,
      ], unorderedEquals([10050, 10063]));
    });

    test('leaves out a mailbox no item holds', () async {
      final ndk = await restartAfter(publishLists);

      await pushMailboxes(ndk, const []);

      expect(relay.receivedEvents, isEmpty);
    });
  });

  group('Mailbox', () {
    late Ndk ndk;
    late String nsec;
    late EventSigner key;
    late EventSigner sender;

    setUp(() {
      ndk = Ndk.emptyBootstrapRelaysConfig();
      nsec = generateMailbox('uid.ovh', signerFactory: signerFactory).key;
      key = signerFactory.create(privateKey: Nip19.decode(nsec));
      sender = signerFactory.createWithNewKeyPair();
    });

    tearDown(() => ndk.destroy());

    Mailbox mailboxOf(
      Ndk ndk, {
      List<String> indexers = const [],
      List<String> blossomServers = const [],
    }) => Mailbox(
      ndk: ndk,
      signer: key,
      indexers: indexers,
      blossomServers: blossomServers,
    );

    Nip01Event rumor(
      int kind,
      String content, {
      int age = 0,
      List<List<String>> tags = const [],
      String? pubkey,
    }) => Nip01Event(
      pubKey: pubkey ?? sender.getPublicKey(),
      kind: kind,
      tags: [...tags],
      content: content,
      createdAt: _now - age,
    );

    test('opens the emails and private messages, the newest first', () async {
      for (final wrap in [
        await _giftWrap(rumor(1301, _email, age: 30), sender, key),
        await _giftWrap(rumor(1301, _htmlEmail, age: 20), sender, key),
        await _giftWrap(rumor(14, 'Lunch at noon?', age: 10), sender, key),
        await _giftWrap(rumor(1, 'A note'), sender, key),
      ]) {
        await ndk.config.cache.saveEvent(wrap);
      }

      final [message, html, email] = await mailboxOf(ndk).messages();

      expect(
        message,
        isA<DirectMessage>()
            .having((m) => m.text, 'text', 'Lunch at noon?')
            .having((m) => m.pubkey, 'pubkey', sender.getPublicKey()),
      );
      expect(
        html,
        isA<Email>().having(
          (m) => m.text,
          'text',
          'Confirm your address <https://example.com/confirm?t=1>',
        ),
      );
      expect(
        email,
        isA<Email>()
            .having((m) => m.from, 'from', 'noreply@example.com')
            .having((m) => m.fromName, 'fromName', 'Example')
            .having((m) => m.subject, 'subject', 'Your code')
            .having((m) => m.text, 'text', 'Your code is 123456')
            .having((m) => m.mime, 'mime', _email)
            .having(
              (m) => m.date.millisecondsSinceEpoch,
              'date',
              (_now - 30) * 1000,
            ),
      );
    });

    test('leaves out a message whose seal is not its sender', () async {
      final forged = rumor(
        14,
        'I am someone else',
        pubkey: signerFactory.createWithNewKeyPair().getPublicKey(),
      );
      await ndk.config.cache.saveEvent(await _giftWrap(forged, sender, key));
      await ndk.config.cache.saveEvent(
        await _giftWrap(rumor(14, 'Hello'), sender, key),
      );

      final messages = await mailboxOf(ndk).messages();

      expect([for (final m in messages) (m as DirectMessage).text], ['Hello']);
    });

    group('UndoableDeletions', () {
      const delay = Duration(milliseconds: 50);
      late Mailbox mailbox;
      late MailMessage message;
      late int settled;
      late UndoableDeletions deletions;

      setUp(() async {
        await ndk.config.cache.saveEvent(
          await _giftWrap(rumor(14, 'Hello'), sender, key),
        );
        mailbox = mailboxOf(ndk);
        message = (await mailbox.messages()).single;
        settled = 0;
        deletions = UndoableDeletions(
          mailbox,
          delay: delay,
          onSettled: () => settled++,
        );
      });

      test('delete a message once the delay passed', () async {
        deletions.delete(message);

        expect(deletions.contains(message.wrapId), isTrue);
        expect(await mailbox.messages(), [message]);
        await _until(() => settled == 1);
        expect(await mailbox.messages(), isEmpty);
        // Until the messages are read again.
        expect(deletions.contains(message.wrapId), isTrue);
      });

      test('keep a message undone in time', () async {
        deletions.delete(message);
        deletions.undo(message.wrapId);

        expect(deletions.contains(message.wrapId), isFalse);
        await Future<void>.delayed(delay * 2);
        expect(settled, 0);
        expect(await mailbox.messages(), [message]);
      });

      test('delete at once what waits when flushed', () async {
        deletions.delete(message);
        await deletions.flush();

        expect(await mailbox.messages(), isEmpty);
        await Future<void>.delayed(delay * 2);
        expect(settled, 1);
      });

      test('give a message back when its deletion fails', () async {
        deletions = UndoableDeletions(
          _FailingMailbox(ndk: ndk, signer: key),
          onSettled: () => settled++,
        );
        deletions.delete(message);

        await expectLater(deletions.flush(), throwsStateError);

        expect(settled, 1);
        expect(deletions.contains(message.wrapId), isFalse);
      });
    });

    group('on its relays', () {
      late MockRelay relay;
      late MockRelay inbox;
      late MockRelay indexer;
      late Ndk reader;

      setUp(() async {
        relay = await _startRelay('mailbox relay');
        inbox = MockRelay(name: 'inbox relay', requireAuthForRequests: true);
        await inbox.startServer();
        addTearDown(inbox.stopServer);
        indexer = await _startRelay('indexer');
        await publishMailboxLists(
          ndk,
          nsec,
          relays: [relay.url],
          inboxRelays: [inbox.url],
          blossomServers: const [],
          indexers: [indexer.url],
        );
        reader = Ndk.emptyBootstrapRelaysConfig();
        addTearDown(reader.destroy);
      });

      Future<Nip01Event> send(Nip01Event rumor) async {
        final wrap = await _giftWrap(rumor, sender, key);
        await ndk.broadcast
            .broadcast(nostrEvent: wrap, specificRelays: [inbox.url])
            .broadcastDoneFuture;
        return wrap;
      }

      test('finds them from the indexers, then fetches its messages', () async {
        await send(rumor(14, 'Hello'));
        final mailbox = mailboxOf(reader, indexers: [indexer.url]);

        expect(
          await mailbox.fetchRelays(),
          unorderedEquals([relay.url, inbox.url]),
        );
        await mailbox.fetch();

        final [message] = await mailbox.messages();
        expect((message as DirectMessage).text, 'Hello');
        expect(inbox.connectionsAuthenticatedAs(key.getPublicKey()), 1);
      });

      test('brings what arrives while subscribed', () async {
        final mailbox = mailboxOf(reader, indexers: [indexer.url]);
        await mailbox.fetchRelays();
        final arrived = mailbox.subscribe().first;
        await _until(
          () => inbox.connectionsAuthenticatedAs(key.getPublicKey()) == 1,
        );

        await send(rumor(14, 'Just now'));
        await arrived;

        final [message] = await mailbox.messages();
        expect((message as DirectMessage).text, 'Just now');
      });

      test('deletes a message, its gift wrap on its relays too', () async {
        final wrap = await send(rumor(14, 'Hello'));
        final mailbox = mailboxOf(reader, indexers: [indexer.url]);
        await mailbox.fetchRelays();
        await mailbox.fetch();
        final [message] = await mailbox.messages();

        await mailbox.delete(message);

        expect(await mailbox.messages(), isEmpty);
        await _until(
          () => inbox.matchingEvents(Filter(ids: [wrap.id])).isEmpty,
        );
        final [request] = inbox.matchingEvents(
          Filter(kinds: [5], authors: [key.getPublicKey()]),
        );
        expect(request.getTags('e'), [wrap.id]);
      });

      test('leaves out a message another device deleted', () async {
        final wrap = await send(rumor(14, 'Hello'));
        final elsewhere = mailboxOf(reader, indexers: [indexer.url]);
        await elsewhere.fetchRelays();
        await elsewhere.fetch();
        final [message] = await elsewhere.messages();
        await elsewhere.delete(message);
        await _until(() => inbox.matchingEvents(Filter(kinds: [5])).isNotEmpty);
        final device = Ndk.emptyBootstrapRelaysConfig();
        addTearDown(device.destroy);
        // Fetched before the deletion.
        await device.config.cache.saveEvent(wrap);

        final mailbox = mailboxOf(device, indexers: [indexer.url]);
        await mailbox.fetchRelays();
        await mailbox.fetch();

        expect(await mailbox.messages(), isEmpty);
      });

      test('deleteAll asks its relays to vanish, and empties its list on the '
          'indexers', () async {
        await send(rumor(14, 'Hello'));
        final mailbox = mailboxOf(reader, indexers: [indexer.url]);
        await mailbox.fetchRelays();
        await mailbox.fetch();
        expect(await mailbox.messages(), isNotEmpty);

        expect(await mailbox.deleteAll(), isEmpty);

        expect(await mailbox.messages(), isEmpty);
        for (final to in [relay, inbox]) {
          final [request] = to.matchingEvents(
            Filter(kinds: [62], authors: [key.getPublicKey()]),
          );
          expect(request.tags, [
            ['relay', 'ALL_RELAYS'],
          ]);
        }
        final [list] = indexer.matchingEvents(
          Filter(kinds: [10002], authors: [key.getPublicKey()]),
        );
        expect(list.tags, isEmpty);
        expect(indexer.matchingEvents(Filter(kinds: [62])), isEmpty);
      });

      test('deleteMailbox deletes it from its key', () async {
        expect(
          await deleteMailbox(reader, nsec, indexers: [indexer.url]),
          isEmpty,
        );

        for (final to in [relay, inbox]) {
          expect(
            to.matchingEvents(
              Filter(kinds: [62], authors: [key.getPublicKey()]),
            ),
            hasLength(1),
          );
        }
      });
    });

    /// Saves the gift wrap of [_email] as too large for one, and returns its
    /// encrypted blob.
    Future<List<int>> saveLargeEmail() async {
      final aes = cryptography.AesGcm.with256bits();
      final secretKey = await aes.newSecretKey();
      final box = await aes.encrypt(utf8.encode(_email), secretKey: secretKey);
      final blob = [...box.cipherText, ...box.mac.bytes];
      await ndk.config.cache.saveEvent(
        await _giftWrap(
          rumor(
            1301,
            '',
            tags: [
              ['x', sha256.convert(blob).toString()],
              ['encryption-algorithm', 'aes-gcm'],
              ['decryption-key', base64Encode(await secretKey.extractBytes())],
              ['decryption-nonce', base64Encode(box.nonce)],
              ['subject', 'Your code'],
              ['mail-from', 'noreply@example.com'],
            ],
          ),
          sender,
          key,
        ),
      );
      return blob;
    }

    test('downloads a large email from Blossom, checking its hash', () async {
      final blob = await saveLargeEmail();
      final wrong = await _startBlobServer([1, 2, 3]);
      final right = await _startBlobServer(blob);
      final mailbox = mailboxOf(ndk, blossomServers: [wrong, right]);

      final [large as Email] = await mailbox.messages();
      expect(large.subject, 'Your code');
      expect(large.from, 'noreply@example.com');
      expect(large.text, isNull);
      expect(large.mime, isNull);

      final email = await mailbox.download(large);
      expect(email.text, 'Your code is 123456');
      expect(email.mime, _email);
      expect(email.wrapId, large.wrapId);
    });

    group('finds the servers', () {
      late MockRelay indexer;
      late MockRelay relay;

      setUp(() async {
        indexer = await _startRelay('indexer');
        relay = await _startRelay('relay');
      });

      /// Sends [events] to [to] only, not to the cache of [ndk].
      Future<void> publish(List<Nip01Event> events, String to) async {
        for (final event in events) {
          await ndk.broadcast
              .broadcast(
                nostrEvent: event,
                specificRelays: [to],
                saveToCache: false,
              )
              .broadcastDoneFuture;
        }
      }

      Future<String> download() async {
        final mailbox = mailboxOf(ndk, indexers: [indexer.url]);
        final [large as Email] = await mailbox.messages();
        return (await mailbox.download(large)).text!;
      }

      test('the mailbox lists, on the relays of its NIP-65 list', () async {
        final blob = await saveLargeEmail();
        final publisher = Ndk.emptyBootstrapRelaysConfig();
        addTearDown(publisher.destroy);
        await publishMailboxLists(
          publisher,
          nsec,
          relays: [relay.url],
          inboxRelays: [relay.url],
          blossomServers: [await _startBlobServer(blob)],
          indexers: [indexer.url],
        );

        expect(await download(), 'Your code is 123456');
      });

      test('never asks the servers nor the relays its sender lists', () async {
        await saveLargeEmail();
        var asked = false;
        final server = await _startServer((_) async => asked = true);
        await publish([
          await signRelayList(
            RelayList(public: {relay.url: ReadWriteMarker.writeOnly}),
            sender,
          ),
        ], indexer.url);
        await publish([
          await signServerList(ServerList(public: [server]), sender),
        ], relay.url);

        await expectLater(download(), throwsA(isA<EmailDownloadException>()));
        expect(asked, isFalse);
        expect(relay.totalRequestedSubscriptionCount, 0);
      });
    });

    test('gives up on a server that sends too much', () async {
      final blob = await saveLargeEmail();
      final chunk = List.filled(1 << 20, 0);
      var sent = 0;
      final endless = await _startServer((response) async {
        // Null once the client left.
        while (sent < 1 << 30 && response.connectionInfo != null) {
          response.add(chunk);
          await response.flush();
          sent += chunk.length;
        }
      });
      final announced = await _startServer(
        (response) async => response.contentLength = 1 << 30,
      );
      final mailbox = mailboxOf(
        ndk,
        blossomServers: [endless, announced, await _startBlobServer(blob)],
      );

      final [large as Email] = await mailbox.messages();
      expect((await mailbox.download(large)).text, 'Your code is 123456');
      expect(sent, lessThan(1 << 30));
    });

    test('leaves out an email that does not tell how to download it', () async {
      final hash = sha256.convert([0]).toString();
      final secretKey = ['decryption-key', base64Encode(List.filled(32, 0))];
      final nonce = ['decryption-nonce', base64Encode(List.filled(12, 0))];
      for (final tags in [
        [
          ['x', '../$hash'],
          secretKey,
          nonce,
        ],
        [
          ['x', hash],
          nonce,
        ],
        [
          ['x', hash],
          secretKey,
        ],
      ]) {
        await ndk.config.cache.saveEvent(
          await _giftWrap(rumor(1301, '', tags: tags), sender, key),
        );
      }

      expect(await mailboxOf(ndk).messages(), isEmpty);
    });

    test('tells when no Blossom server has a large email', () async {
      await ndk.config.cache.saveEvent(
        await _giftWrap(
          rumor(
            1301,
            '',
            tags: [
              [
                'x',
                sha256.convert([0]).toString(),
              ],
              ['decryption-key', base64Encode(List.filled(32, 0))],
              ['decryption-nonce', base64Encode(List.filled(12, 0))],
            ],
          ),
          sender,
          key,
        ),
      );
      final mailbox = mailboxOf(
        ndk,
        blossomServers: [
          await _startBlobServer([1, 2, 3]),
        ],
      );

      final [large as Email] = await mailbox.messages();
      expect(mailbox.download(large), throwsA(isA<EmailDownloadException>()));
    });
  });
}

final _now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

const _email =
    'From: Example <noreply@example.com>\r\n'
    'To: npub1abc@uid.ovh\r\n'
    'Subject: Your code\r\n'
    'MIME-Version: 1.0\r\n'
    'Content-Type: multipart/alternative; boundary="b"\r\n'
    '\r\n'
    '--b\r\n'
    'Content-Type: text/plain; charset=utf-8\r\n'
    '\r\n'
    'Your code is 123456\r\n'
    '--b\r\n'
    'Content-Type: text/html; charset=utf-8\r\n'
    '\r\n'
    '<p>Your code is <b>123456</b></p>\r\n'
    '--b--\r\n';

const _htmlEmail =
    'From: noreply@example.com\r\n'
    'Subject: Confirm\r\n'
    'MIME-Version: 1.0\r\n'
    'Content-Type: text/html; charset=utf-8\r\n'
    '\r\n'
    '<html><head><style>p {}</style></head><body>'
    '<p><a href="https://example.com/confirm?t=1">Confirm your address</a></p>'
    '</body></html>\r\n';

/// [rumor] sealed by [sender], gift wrapped to [recipient], as NIP-59 does.
Future<Nip01Event> _giftWrap(
  Nip01Event rumor,
  EventSigner sender,
  EventSigner recipient,
) async {
  final seal = await sender.sign(
    Nip01Event(
      pubKey: sender.getPublicKey(),
      kind: GiftWrap.kSealEventKind,
      tags: const [],
      content: (await sender.encryptNip44(
        plaintext: Nip01EventModel.fromEntity(rumor).toJsonString(),
        recipientPubKey: recipient.getPublicKey(),
      ))!,
    ),
  );
  return GiftWrap.wrapEvent(
    recipientPublicKey: recipient.getPublicKey(),
    sealEvent: seal,
    eventSignerFactory: const Bip340EventSignerFactory(),
  );
}

/// A Blossom server that gives [blob] for any hash, and its URL.
Future<String> _startBlobServer(List<int> blob) =>
    _startServer((response) async => response.add(blob));

Future<String> _startServer(
  Future<void> Function(HttpResponse response) respond,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    try {
      await respond(request.response);
      await request.response.close();
    } on IOException {
      // The client left before the end.
    }
  });
  return 'http://localhost:${server.port}';
}

Future<MockRelay> _startRelay(String name) async {
  final relay = MockRelay(name: name);
  await relay.startServer();
  addTearDown(relay.stopServer);
  return relay;
}

/// Polls [condition], as the mock relay tells nothing when it changes.
Future<void> _until(bool Function() condition) async {
  while (!condition()) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _FailingMailbox extends Mailbox {
  _FailingMailbox({required super.ndk, required super.signer});

  @override
  Future<void> delete(MailMessage message) => throw StateError('disk full');
}
