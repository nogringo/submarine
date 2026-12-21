import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:ndk/ndk.dart';
import 'package:sembast_web/sembast_web.dart';
import 'package:nostr_passwords/nostr_passwords.dart'
    show
        defaultIndexerRelays,
        defaultVaultRelays,
        generateBirthDate,
        generateFirstName,
        generateLastName,
        generateMailbox,
        generateNostrKey,
        generatePassphrase,
        generatePhoneNumber,
        parseRelayUrl,
        parseServerUrl;
import 'package:submarine_extension_core/auto_lock.dart';
import 'package:submarine_extension_core/bitwarden_files.dart';
import 'package:submarine_extension_core/core.dart';
import 'package:submarine_extension_core/device_key.dart';
import 'package:submarine_extension_core/generator.dart';
import 'package:submarine_extension_core/js_crypto.dart';
import 'package:submarine_extension_core/js_events.dart';
import 'package:submarine_extension_core/js_keep_awake.dart';
import 'package:submarine_extension_core/js_lock_alarm.dart';
import 'package:submarine_extension_core/js_storage.dart';
import 'package:submarine_extension_core/mail_settings.dart';
import 'package:submarine_extension_core/reopenable.dart';
import 'package:submarine_extension_core/sync.dart';
import 'package:submarine_extension_core/totp.dart';
import 'package:submarine_extension_core/vaults.dart';

void main() {
  const local = JsStorage.local();
  const session = JsStorage.session();
  final deviceKey = DeviceKey(local, session);
  final autoLock = AutoLock(deviceKey, local, session, const JsLockAlarm());
  final vaults = Vaults(local, const JsEventSignerFactory(), deviceKey);
  final mail = MailSettings(local);
  // The database opens once a popup asks for the sync or the items, not at
  // each wake.
  final syncs = Reopenable(
    () => _openSync(vaults, mail),
    (sync) => sync.close(),
  );
  Future<VaultSync> sync() => syncs.open();
  // Whether a popup is open, for the sync to start again once unlocked.
  var popupOpen = false;
  Future<void> lock() async {
    await deviceKey.lock();
    await session.remove(_itemDraftKey);
    autoLock.cancel();
    await syncs.close();
    emitVaultsChanged();
  }

  final core = Core(
    before: () async {
      if (await autoLock.expired()) await lock();
    },
    {
      'lockState': (_) async => {
        'hasPassword': await deviceKey.hasPassword,
        'locked': await deviceKey.locked,
      },
      'setLockPassword': (args) async {
        await deviceKey.setPassword(args['password'] as String);
        await autoLock.used();
        emitVaultsChanged();
        return null;
      },
      'changeLockPassword': (args) async {
        final changed = await deviceKey.changePassword(
          args['current'] as String,
          args['password'] as String,
        );
        if (!changed) throw CoreException('wrongLockPassword');
        return null;
      },
      'removeLockPassword': (args) async {
        if (!await deviceKey.removePassword(args['current'] as String)) {
          throw CoreException('wrongLockPassword');
        }
        autoLock.cancel();
        emitVaultsChanged();
        return null;
      },
      'forgetVaults': (_) async {
        autoLock.cancel();
        await vaults.forget();
        // Every vault goes: the ndk cache, the sync coverage and the versions.
        await syncs.close(
          () => databaseFactoryWebWorker.deleteDatabase(_databaseName),
        );
        await deviceKey.forget();
        await session.remove(_itemDraftKey);
        emitVaultsChanged();
        return null;
      },
      'lock': (_) async {
        await lock();
        return null;
      },
      'unlock': (args) async {
        if (!await deviceKey.unlock(args['password'] as String)) {
          throw CoreException('wrongLockPassword');
        }
        await autoLock.used();
        if (popupOpen) await (await sync()).start();
        emitVaultsChanged();
        return null;
      },
      'used': (_) async {
        await autoLock.used();
        return null;
      },
      // What the lock alarm wakes the background for: [Core.before] locks.
      'lockIfIdle': (_) async => null,
      'lockTimeout': (_) async => (await autoLock.timeout()).name,
      'setLockTimeout': (args) async {
        await autoLock.setTimeout(
          LockTimeout.values.byName(args['timeout'] as String),
        );
        return null;
      },
      'generatePassphrase': (_) async => generatePassphrase(),
      'generate': (args) async => generate(
        args['settings'] as Map<String, dynamic>? ?? const {},
        username: args['username'] as bool? ?? false,
      ),
      'generateValue': (args) async => switch (args['kind']) {
        'firstName' => generateFirstName(),
        'lastName' => generateLastName(),
        'birthDate' => generateBirthDate(),
        'phoneNumber' => generatePhoneNumber(
          locale:
              (globalContext['navigator'] as JSObject)['language'].dartify()
                  as String?,
        ),
        final kind => throw CoreException('unknownKind', '$kind'),
      },
      'generateNostrKey': (_) async {
        final key = generateNostrKey(
          signerFactory: const JsEventSignerFactory(),
        );
        return {'nsec': key.nsec, 'npub': key.npub};
      },
      'vaults': (_) => vaults.list(),
      'addVault': (args) async {
        final vault = await vaults.add(
          key: args['key'] as String,
          password: args['password'] as String?,
          name: args['name'] as String,
          color: args['color'] as int,
        );
        if (syncs.current case final current?) await (await current).update();
        return vault;
      },
      'createVault': (args) async {
        final vault = await vaults.create(
          name: args['name'] as String,
          color: args['color'] as int,
        );
        if (syncs.current case final current?) await (await current).update();
        return vault;
      },
      'editVault': (args) => vaults.edit(
        args['vault'] as String,
        name: args['name'] as String?,
        color: args['color'] as int?,
      ),
      'vaultKey': (args) => vaults.key(args['vault'] as String),
      'encryptVaultKey': (args) => vaults.encryptedKey(
        args['vault'] as String,
        args['password'] as String,
      ),
      'removeVault': (args) async {
        final record = await vaults.remove(args['vault'] as String);
        await (await sync()).forget(record);
        emitVaultsChanged();
        return null;
      },
      'startSync': (_) async {
        popupOpen = true;
        if (!await deviceKey.locked) await (await sync()).start();
        return null;
      },
      'stopSync': (_) async {
        popupOpen = false;
        await (await syncs.current)?.stop();
        if (await autoLock.locksOnClose() && !await deviceKey.locked) {
          await lock();
        }
        return null;
      },
      'syncNow': (args) async =>
          (await sync()).syncNow(pubkey: args['vault'] as String?),
      'syncStates': (_) async => (await sync()).states(),
      'reconcileVault': (args) async {
        await (await sync()).reconcile(args['vault'] as String);
        return null;
      },
      'vaultLists': (args) async =>
          (await sync()).lists(args['vault'] as String),
      'setRelays': (args) async {
        await (await sync()).setRelays(
          pubkey: args['vault'] as String,
          public: (args['public'] as List).cast(),
          private: (args['private'] as List).cast(),
        );
        return null;
      },
      'setServers': (args) async {
        await (await sync()).setServers(
          pubkey: args['vault'] as String,
          public: (args['public'] as List).cast(),
          private: (args['private'] as List).cast(),
        );
        return null;
      },
      'parseAddress': (args) async => switch (args['list']) {
        'relays' => parseRelayUrl(args['text'] as String),
        'servers' => parseServerUrl(args['text'] as String),
        final list => throw CoreException('unknownList', '$list'),
      },
      'items': (args) async => (await sync()).items(
        pubkey: args['vault'] as String?,
        query: args['query'] as String? ?? '',
        url: args['url'] as String?,
        filter: args['filter'] ?? 'all',
      ),
      'itemTypes': (args) async =>
          (await sync()).itemTypes(pubkey: args['vault'] as String?),
      'createItem': (args) async => {
        'id': await (await sync()).createItem(
          pubkey: args['vault'] as String,
          cipher: args['cipher'] as Map<String, dynamic>,
        ),
      },
      'importItems': (args) async {
        await (await sync()).importItems(
          pubkey: args['vault'] as String,
          ciphers: args['ciphers'] as List<Object?>,
        );
        return null;
      },
      'openExport': (args) =>
          openExport(args['source'] as String, args['password'] as String?),
      'exportVault': (args) async => (await sync()).exportVault(
        pubkey: args['vault'] as String,
        password: args['password'] as String?,
      ),
      'updateItem': (args) async {
        await (await sync()).updateItem(
          pubkey: args['vault'] as String,
          base: args['base'] as List<Object?>,
          cipher: args['cipher'] as Map<String, dynamic>,
        );
        return null;
      },
      'setFavorite': (args) async {
        await (await sync()).setFavorite(
          pubkey: args['vault'] as String,
          id: args['id'] as String,
          favorite: args['favorite'] as bool,
        );
        return null;
      },
      'trashItem': (args) async {
        await (await sync()).trashItem(
          pubkey: args['vault'] as String,
          id: args['id'] as String,
        );
        return null;
      },
      'restoreItem': (args) async {
        await (await sync()).restoreItem(
          pubkey: args['vault'] as String,
          id: args['id'] as String,
        );
        return null;
      },
      'deleteItem': (args) async {
        await (await sync()).deleteItem(
          pubkey: args['vault'] as String,
          id: args['id'] as String,
        );
        return null;
      },
      'totp': (args) async => totp(
        args['key'] as String,
        DateTime.fromMillisecondsSinceEpoch(args['at'] as int),
      ),
      'item': (args) async => (await sync()).item(
        pubkey: args['vault'] as String,
        id: args['id'] as String,
      ),
      'mailSettings': (_) => mail.toJson(),
      'setMailBridge': (args) async {
        await mail.setBridge(args['text'] as String);
        return null;
      },
      'setMailList': (args) async {
        await mail.setUrls(
          MailList.values.byName(args['list'] as String),
          (args['urls'] as List).cast(),
        );
        return null;
      },
      'generateMailbox': (_) async {
        final mailbox = generateMailbox(
          await mail.bridge(),
          signerFactory: const JsEventSignerFactory(),
        );
        return {'key': mailbox.key, 'address': mailbox.address};
      },
      'inbox': (args) async =>
          (await sync()).inboxes.messages(args['key'] as String),
      'syncInbox': (args) async {
        await (await sync()).inboxes.sync(args['key'] as String);
        return null;
      },
      'closeInbox': (args) async {
        await (await syncs.current)?.inboxes.close(args['key'] as String);
        return null;
      },
      'inboxMessage': (args) async => (await sync()).inboxes.message(
        args['key'] as String,
        args['wrapId'] as String,
      ),
      'deleteMessage': (args) async {
        await (await sync()).inboxes.delete(
          args['key'] as String,
          args['wrapId'] as String,
        );
        return null;
      },
      'undoDeleteMessage': (args) async {
        (await sync()).inboxes.undoDelete(
          args['key'] as String,
          args['wrapId'] as String,
        );
        return null;
      },
    },
  );
  globalContext['submarineCore'] = createJSInteropWrapper(_JsCore(core));
}

const _databaseName = 'submarine';

/// Where the popup keeps the item form it leaves unsaved, see `item-draft.ts`.
const _itemDraftKey = 'itemDraft';

/// The local relay of the end-to-end tests, in place of every other, see
/// `e2e/relay.ts`.
const _testRelay = String.fromEnvironment('TEST_RELAY');

Future<VaultSync> _openSync(Vaults vaults, MailSettings mail) async {
  // The ndk cache, the sync coverage and the versions opened, together: the
  // coverage must never outlive the cache it describes.
  final database = await databaseFactoryWebWorker.openDatabase(_databaseName);
  final ndk = Ndk(
    NdkConfig(
      eventVerifier: JsEventVerifier(),
      eventSignerFactory: const JsEventSignerFactory(),
      cache: SembastCacheManager(database),
      // The vaults' relays only: no bootstrap relay learns about the vaults.
      bootstrapRelays: [],
      logLevel: LogLevel.warning,
    ),
  );
  return VaultSync(
    ndk: ndk,
    database: database,
    vaults: vaults,
    mail: mail,
    onChanged: emitVaultsChanged,
    onSending: (sending) => keepAwake(sending),
    onInboxChanged: emitInboxChanged,
    relays: _testRelay.isEmpty ? defaultVaultRelays : const [_testRelay],
    indexers: _testRelay.isEmpty ? defaultIndexerRelays : const [_testRelay],
  );
}

@JSExport()
class _JsCore {
  _JsCore(this._core);

  final Core _core;

  JSPromise<JSString> call(String method, String args) =>
      _core.handle(method, args).then((reply) => reply.toJS).toJS;
}
