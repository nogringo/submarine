import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show HttpOverrides, HttpServer, InternetAddress, WebSocketTransformer;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show FlutterSecureStorage;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ndk/ndk.dart';
import 'package:nostr_passwords/nostr_passwords.dart';
import 'package:sembast/sembast.dart' show Database;
import 'package:sembast/sembast_memory.dart' show newDatabaseFactoryMemory;
import 'package:submarine/src/app.dart';
import 'package:submarine/src/clipboard.dart';
import 'package:submarine/src/generator/generator_settings.dart';
import 'package:submarine/src/items/field_tile.dart';
import 'package:submarine/src/lock/app_lock.dart';
import 'package:submarine/src/lock/device_key.dart';
import 'package:submarine/src/mail/mail_settings.dart';
import 'package:submarine/src/screen_capture.dart';
import 'package:submarine/src/screens/filter_column.dart';
import 'package:submarine/src/storage_error_app.dart';
import 'package:submarine/src/theme/appearance.dart';
import 'package:submarine/src/vaults/vault_storage.dart';
import 'package:submarine/src/vaults/vaults.dart';
import 'package:submarine/src/widgets/copy_button.dart';
import 'package:submarine/src/widgets/settings_tile.dart';
import 'package:submarine/src/widgets/sonar.dart';
import 'package:sync_engine_shim_for_ndk/sync_engine_shim_for_ndk.dart';

void main() {
  late Ndk ndk;
  late Database database;
  late SyncEngine engine;
  late List<String> vaultRelays;
  late Vaults vaults;
  late SymmetricCryptoKey deviceKey;
  late AppLock lock;
  late FakeDeviceAuth deviceAuth;
  late Appearance appearance;
  late AppClipboard clipboard;
  late ScreenCapture screenCapture;
  late MailSettings mail;

  final github = Cipher(
    type: CipherType.login,
    name: 'GitHub',
    notes: 'Recovery codes are in the safe.',
    login: Login(
      uris: [LoginUri('https://github.com')],
      username: 'alice-dev',
      password: 'Tr0ub4dor&3',
    ),
  );

  /// Vaults on [relays], none by default, whose cache already holds [items] in
  /// a vault named Personal when there are any, next to an empty Family vault
  /// if [withFamily] and a Signed vault held by [signer], holding
  /// [signedItems] made with [signerKey]. The app locks as [lockSettings] say,
  /// behind a device that lets the user in until told otherwise.
  Future<void> open(
    WidgetTester tester, {
    List<Cipher> items = const [],
    bool withFamily = false,
    SignerLogin? signer,
    EventSigner? signerKey,
    List<Cipher> signedItems = const [],
    LockSettings? lockSettings,
    List<String> relays = const [],
  }) => tester.runAsync(() async {
    ndk = Ndk(
      NdkConfig(
        cache: MemCacheManager(),
        eventVerifier: Bip340EventVerifier(),
        bootstrapRelays: [],
        logLevel: LogLevel.off,
        pendingDeliveryRetriesEnabled: false,
      ),
    );
    var records = <VaultRecord>[];
    if (items.isNotEmpty) {
      final factory = const Bip340EventSignerFactory();
      final (privateKey, _) = factory.generateKeyPair();
      final signer = factory.create(privateKey: privateKey);
      final vault = Vault(ndk: ndk, signer: signer, relays: const []);
      for (final cipher in items) {
        await vault.createItem(cipher);
      }
      records = [
        VaultRecord(
          login: KeyLogin(privateKey),
          name: 'Personal',
          color: VaultColor.blue.color,
        ),
      ];
    }
    if (withFamily) {
      records.add(
        VaultRecord(
          login: KeyLogin(
            const Bip340EventSignerFactory().generateKeyPair().$1,
          ),
          name: 'Family',
          color: VaultColor.orange.color,
        ),
      );
    }
    if (signer != null) {
      records.add(
        VaultRecord(
          login: signer,
          name: 'Signed',
          color: VaultColor.green.color,
        ),
      );
    }
    if (signerKey != null) {
      final vault = Vault(ndk: ndk, signer: signerKey, relays: const []);
      for (final cipher in signedItems) {
        await vault.createItem(cipher);
      }
    }
    deviceKey = SymmetricCryptoKey.generate();
    FlutterSecureStorage.setMockInitialValues({
      'vaultsKey': base64.encode(deviceKey.bytes),
      if (records.isNotEmpty)
        'vaults': await deviceKey.encryptString(
          jsonEncode([for (final r in records) r.toJson()]),
        ),
      if (lockSettings != null) 'lock': jsonEncode(lockSettings.toJson()),
    });
    database = await newDatabaseFactoryMemory().openDatabase('sync');
    engine = SyncEngine(ndk, store: SembastSyncStore(database));
    vaultRelays = relays;
    vaults = await Vaults.load(
      ndk: ndk,
      engine: engine,
      storage: VaultStorage(),
      database: database,
      relays: relays,
      indexers: const [],
      signerPatience: Duration.zero,
    );
    lock = await AppLock.load(
      vaults: vaults,
      auth: deviceAuth = FakeDeviceAuth(),
    );
    while (vaults.all.any((vault) => !vault.loaded)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    appearance = await Appearance.load();
    clipboard = await AppClipboard.load();
    screenCapture = await ScreenCapture.load();
    mail = await MailSettings.load();
  });

  /// Starts the app again on the same device, which keeps its storage and its
  /// databases. Waits for each vault to load, or to wait for its signer.
  Future<void> restart(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await vaults.pauseSync();
      vaults.dispose();
      lock.dispose();
      vaults = await Vaults.load(
        ndk: ndk,
        engine: engine,
        storage: VaultStorage(),
        database: database,
        relays: vaultRelays,
        indexers: const [],
        signerPatience: Duration.zero,
      );
      lock = await AppLock.load(vaults: vaults, auth: deviceAuth);
      while (vaults.all.any(
        (vault) =>
            !vault.loaded &&
            !vault.waitingForSigner &&
            !(vault.locked && !vault.unlocking),
      )) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
  }

  /// The vaults saved on the device, decrypted.
  Future<List<dynamic>> savedVaults() async => jsonDecode(
    (await deviceKey.decryptString(
      (await const FlutterSecureStorage().read(key: 'vaults'))!,
    ))!,
  ) as List;

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    lock.dispose();
    appearance.dispose();
    clipboard.dispose();
    screenCapture.dispose();
    mail.dispose();
    await tester.runAsync(() async {
      await vaults.pauseSync();
      vaults.dispose();
      await ndk.destroy();
    });
  }

  void setScreen(WidgetTester tester, Size size, {Locale? locale}) {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    if (locale != null) tester.platformDispatcher.localesTestValue = [locale];
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  }

  /// Starts [relays] for the vaults to sync from, until the test ends.
  Future<void> startRelays(
    WidgetTester tester,
    List<_EmptyRelay> relays,
  ) async {
    // flutter_test answers every HTTP request, websockets included, with 400.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    await tester.runAsync(
      () => Future.wait([for (final relay in relays) relay.start()]),
    );
    addTearDown(
      () => tester.runAsync(
        () => Future.wait([for (final relay in relays) relay.stop()]),
      ),
    );
  }

  /// Starts a relay for the email addresses saved from now on, as the default
  /// ones are out of reach in a test, and returns it.
  Future<_EmptyRelay> startMailRelay(WidgetTester tester) async {
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    await tester.runAsync(() async {
      for (final list in [MailList.address, MailList.inbox]) {
        await mail.setUrls(list, [relay.url]);
      }
    });
    return relay;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// [text] in the open dialog, not on the screen behind it.
  Finder inDialog(String text) =>
      find.descendant(of: find.byType(Dialog), matching: find.text(text));

  /// A tooltip kept out of semantics, which [CommonFinders.byTooltip] only
  /// finds on the SDK's own Tooltip, not on material_ui's.
  Finder silentTooltip(String message) => find.byWidgetPredicate(
    (widget) => widget is Tooltip && widget.message == message,
  );

  /// Drags [handle] by [dy], slowly enough for a reorderable list to follow.
  Future<void> dragBy(WidgetTester tester, Finder handle, double dy) async {
    final gesture = await tester.startGesture(tester.getCenter(handle));
    final steps = (dy.abs() / 20).ceil();
    for (var i = 0; i < steps; i++) {
      await gesture.moveBy(Offset(0, dy / steps));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await gesture.up();
    await settle(tester);
  }

  bool saveEnabled(WidgetTester tester) => tester
      .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'))
      .enabled;

  /// Taps [button], whose write needs real time to reach the cache.
  Future<void> write(WidgetTester tester, Finder button) async {
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(button);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);
  }

  /// Lets work started on the clock of the test run in real time, frames in
  /// between, until [done], for 2 seconds at most. Nothing created on that
  /// clock may be awaited in [WidgetTester.runAsync]: it would wait forever.
  Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
    await settle(tester);
  }

  /// Taps [button] on the clock of the test, which the lock counts idle time
  /// with, until the vaults open and read their items again.
  Future<void> unlockWith(WidgetTester tester, Finder button) async {
    await tester.tap(button);
    await pumpUntil(
      tester,
      () => !vaults.closed && vaults.all.every((vault) => vault.loaded),
    );
  }

  /// Taps [button], then lets its work run in real time, frames in between,
  /// until [done]: deriving the key of a file password takes an isolate.
  Future<void> tapUntil(
    WidgetTester tester,
    Finder button,
    bool Function() done,
  ) async {
    await tester.pump();
    await tester.runAsync(() async => tester.tap(button));
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await settle(tester);
  }

  /// Sets [password] as the lock password from the settings on screen.
  Future<void> setLockPassword(WidgetTester tester, String password) async {
    await tester.tap(find.text('Set up'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Lock password'),
      password,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Confirm the password'),
      password,
    );
    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Save'),
      () => lock.hasPassword,
    );
  }

  /// Opens the menu of [button] in real time, where the callback of its items
  /// gets registered, so that they write in real time too.
  Future<void> openMenu(WidgetTester tester, Finder button) =>
      write(tester, button);

  /// What the app copies, through the clipboard of Android in tests.
  List<Object?> watchClipboard(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('submarine/clipboard');
    final copies = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      copies.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    return copies;
  }

  Finder settingsButton(String title, String label) => find.descendant(
    of: find.widgetWithText(SettingsTile, title),
    matching: find.text(label),
  );

  Finder settingsSwitch(String title) => find.descendant(
    of: find.widgetWithText(SettingsTile, title),
    matching: find.byType(Switch),
  );

  /// Opens the menu of the row of [name] in real time, as [openMenu] does,
  /// from a right click or else a long press.
  Future<void> openRowMenu(
    WidgetTester tester,
    String name, {
    bool longPress = false,
  }) async {
    final row = find.descendant(
      of: find.byType(ListView),
      matching: find.text(name),
    );
    await tester.pump();
    await tester.runAsync(() async {
      if (longPress) {
        final gesture = await tester.startGesture(tester.getCenter(row));
        await Future<void>.delayed(
          kLongPressTimeout + const Duration(milliseconds: 100),
        );
        await gesture.up();
      } else {
        await tester.tap(row, buttons: kSecondaryButton);
      }
    });
    await settle(tester);
  }

  Finder ncryptsecText() => find.byWidgetPredicate(
    (widget) =>
        widget is Text && (widget.data?.startsWith('ncryptsec1') ?? false),
  );

  testWidgets('welcomes a device without vaults, then creates one', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.text('SUBMARINE'), findsOneWidget);
    expect(find.textContaining('Nostr'), findsOneWidget);
    await tester.tap(find.text('Built on Nostr'));
    await settle(tester);
    expect(find.textContaining('Nostr relays'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await settle(tester);

    await tester.tap(find.text('Create a vault'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'Family');
    await tester.runAsync(() async {
      await tester.tap(find.text('Create'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);

    expect(find.text('Save the vault key'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Later'), findsOneWidget);
    final passwordField = find.widgetWithText(TextField, 'Key password');
    final encryptButton = find.widgetWithText(FilledButton, 'Encrypt the key');
    await tester.enterText(passwordField, 'too short');
    await tester.tap(encryptButton);
    await settle(tester);
    expect(
      tester.widget<TextField>(passwordField).decoration!.errorText,
      'At least 12 characters.',
    );

    const password = 'correct horse battery';
    await tester.enterText(passwordField, password);
    await tester.enterText(
      find.widgetWithText(TextField, 'Confirm the password'),
      password,
    );
    await tapUntil(
      tester,
      encryptButton,
      () => ncryptsecText().evaluate().isNotEmpty,
    );
    final ncryptsec = tester.widget<Text>(ncryptsecText()).data!;
    final privateKey = await tester.runAsync(
      () => decryptVaultKey(ncryptsec, password),
    );
    expect(privateKey, isNotNull);
    expect(
      vaults.all.single.record.login,
      isA<KeyLogin>().having((login) => login.privateKey, 'key', privateKey),
    );
    expect(await savedVaults(), [vaults.all.single.record.toJson()]);

    await tester.tap(find.text('Done'));
    await settle(tester);

    expect(find.text('Family'), findsOneWidget);
    await close(tester);
  });

  testWidgets('reads an item on a phone, in French', (tester) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.text('Tous les coffres'), findsOneWidget);
    expect(find.text('alice-dev'), findsOneWidget);
    await tester.tap(find.text('GitHub'));
    await settle(tester);

    expect(find.text('Nom d\'utilisateur'), findsOneWidget);
    expect(find.text('Mot de passe'), findsOneWidget);
    expect(find.text('Recovery codes are in the safe.'), findsOneWidget);
    expect(find.textContaining('Tr0ub4dor'), findsNothing);
    await tester.tap(find.byTooltip('Afficher'));
    await settle(tester);
    expect(find.textContaining('Tr0ub4dor&3'), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('Tous les coffres'), findsOneWidget);
    await close(tester);
  });

  testWidgets('shows the vaults, the items and the item side by side', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.byTooltip('Personal'), findsOneWidget);
    expect(find.text('Select an item to see it here.'), findsOneWidget);
    await tester.tap(find.text('GitHub'));
    await settle(tester);

    expect(find.text('Username'), findsOneWidget);
    expect(find.text('https://github.com'), findsOneWidget);
    expect(find.text('GitHub'), findsNWidgets(2));
    await close(tester);
  });

  testWidgets('shows the verification code and the seconds it has left', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        Cipher.fromJson(github.toJson())..login!.totp = 'JBSWY3DPEHPK3PXP',
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);

    expect(find.text('Verification code'), findsOneWidget);
    final code = find.textContaining(RegExp(r'^\d{3} \d{3}$'));
    expect(code, findsOneWidget);
    final seconds = find.descendant(
      of: find.ancestor(of: code, matching: find.byType(Row)).first,
      matching: find.textContaining(RegExp(r'^\d{1,2}$')),
    );
    expect(seconds, findsOneWidget);
    expect(
      int.parse(tester.widget<Text>(seconds).data!),
      inInclusiveRange(1, 30),
    );
    await close(tester);
  });

  testWidgets('filters the items in a column of their own on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
        Cipher(
          type: CipherType.login,
          name: 'Old bank',
          login: Login(username: 'alice'),
          deletedDate: DateTime.utc(2026, 10, 1),
        ),
        Cipher(
          type: CipherType.login,
          name: 'Old mail',
          archivedDate: DateTime.utc(2026, 10, 2),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    Finder countOf(String filter) => find.descendant(
      of: find
          .ancestor(
            of: find.descendant(
              of: find.byType(FilterColumn),
              matching: find.text(filter),
            ),
            matching: find.byType(Row),
          )
          .first,
      matching: find.byWidgetPredicate(
        (widget) => widget is Text && int.tryParse(widget.data ?? '') != null,
      ),
    );
    // Submarine does not support the archive yet.
    expect(tester.widget<Text>(countOf('All items')).data, '3');
    expect(tester.widget<Text>(countOf('Logins')).data, '2');
    expect(find.text('Old mail'), findsOneWidget);
    expect(find.text('Archive'), findsNothing);
    expect(tester.widget<Text>(countOf('Secure notes')).data, '1');
    expect(tester.widget<Text>(countOf('Trash')).data, '1');
    expect(find.text('Cards'), findsNothing);
    expect(find.text('Old bank'), findsNothing);

    await tester.tap(find.text('Trash'));
    await settle(tester);
    expect(find.text('Trash'), findsNWidgets(2));
    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('Old bank'));
    await settle(tester);
    expect(find.text('Old bank'), findsNWidgets(2));
    expect(find.text('alice'), findsNWidgets(2));
    await close(tester);
  });

  testWidgets('keeps the item open in the lists that hold it on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        Cipher(
          type: CipherType.login,
          name: 'GitHub',
          favorite: true,
          login: Login(username: 'alice-dev'),
        ),
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
      ],
      withFamily: true,
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Favorites'));
    await settle(tester);
    expect(find.text('alice-dev'), findsNWidgets(2));
    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);
    expect(find.text('alice-dev'), findsNWidgets(2));
    await tester.tap(find.text('Secure notes'));
    await settle(tester);
    expect(find.text('Select an item to see it here.'), findsOneWidget);

    await tester.tap(find.text('All items'));
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    expect(find.text('Select an item to see it here.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('leaves the filter column out below a desktop width', (
    tester,
  ) async {
    setScreen(tester, const Size(900, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.byType(FilterColumn), findsNothing);
    expect(find.text('All vaults'), findsOneWidget);
    expect(find.byTooltip('Sync now'), findsOneWidget);
    await close(tester);
  });

  testWidgets('searches the items from Ctrl+F on a desktop', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.text('Search'), findsOneWidget);
    expect(find.text('Ctrl+F'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );

    await tester.enterText(find.byType(TextField), 'alarm');
    await settle(tester);
    expect(find.text('Alarm code'), findsOneWidget);
    expect(find.text('GitHub'), findsNothing);
    expect(find.text('Ctrl+F'), findsNothing);

    await tester.enterText(find.byType(TextField), 'bank');
    await settle(tester);
    expect(find.text('No items match your search.'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear the search'));
    await settle(tester);
    expect(find.text('Alarm code'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'github.com');
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    expect(find.text('Username'), findsOneWidget);
    expect(find.text('Alarm code'), findsNothing);

    await tester.tap(find.byType(TextField));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Alarm code'), findsOneWidget);
    expect(find.text('github.com'), findsNothing);
    await close(tester);
  });

  testWidgets('keeps the search on a phone, back from an item', (tester) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.text('Rechercher'), findsOneWidget);
    expect(find.text('Ctrl+F'), findsNothing);
    await tester.enterText(find.byType(TextField), 'git');
    await settle(tester);
    expect(find.text('Alarm code'), findsNothing);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    expect(find.text('Nom d\'utilisateur'), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('git'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Alarm code'), findsNothing);
    await close(tester);
  });

  testWidgets('creates a login in the vault of choice on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github], withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    expect(find.text('New login'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.enterText(find.widgetWithText(TextField, 'Username'), 'bob');
    await write(tester, find.text('Save'));
    expect(find.text('Give the item a name.'), findsOneWidget);

    await tester.tap(find.text('Personal'));
    await settle(tester);
    await tester.tap(find.text('Family').last);
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Netflix');
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'hunter2',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Website'),
      'netflix.com',
    );
    await write(tester, find.text('Save'));

    expect(find.text('Netflix'), findsNWidgets(2));
    expect(find.text('Username'), findsOneWidget);
    final [item] = (await tester.runAsync(vaults.all.last.vault.items))!;
    expect(item.cipher.name, 'Netflix');
    expect(item.cipher.login!.username, 'bob');
    expect(item.cipher.login!.password, 'hunter2');
    expect(item.cipher.login!.uris.single.uri, 'netflix.com');
    await close(tester);
  });

  testWidgets('edits a login, and keeps what the form leaves out', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        Cipher(
          type: CipherType.login,
          name: 'GitHub',
          notes: 'Recovery codes are in the safe.',
          login: Login(
            uris: [
              LoginUri('https://github.com', match: UriMatchStrategy.host),
            ],
            username: 'alice-dev',
            password: 'Tr0ub4dor&3',
          ),
          fields: [Field(name: 'PIN', value: '1234')],
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    expect(find.text('Edit item'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.tap(find.text('Add a website'));
    await settle(tester);
    expect(saveEnabled(tester), isFalse);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'correct horse',
    );
    await tester.pump();
    expect(saveEnabled(tester), isTrue);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'Tr0ub4dor&3',
    );
    await tester.pump();
    expect(saveEnabled(tester), isFalse);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'correct horse',
    );
    await write(tester, find.text('Save'));

    expect(find.text('Password history'), findsOneWidget);
    final [item] = (await tester.runAsync(vaults.all.single.vault.items))!;
    expect(item.hasConflict, isFalse);
    final cipher = item.cipher;
    expect(cipher.login!.password, 'correct horse');
    expect(cipher.passwordHistory.single.password, 'Tr0ub4dor&3');
    expect(cipher.login!.uris.single.match, UriMatchStrategy.host);
    expect(cipher.fields.single.value, '1234');
    expect(cipher.notes, 'Recovery codes are in the safe.');
    await close(tester);
  });

  testWidgets('adds, edits, renames, deletes and moves custom fields', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    await open(
      tester,
      items: [
        Cipher(
          type: CipherType.login,
          name: 'GitHub',
          login: Login(username: 'alice-dev'),
          fields: [
            Field.fromJson({
              'name': 'PIN',
              'value': '1234',
              'type': 0,
              'futureKey': 'kept',
            }),
            Field(name: 'Remember me', value: 'false', type: FieldType.boolean),
            Field(name: 'Old question', value: 'Rex'),
          ],
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    expect(find.text('Custom fields'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
    await tester.tap(find.text('Remember me'));
    await settle(tester);

    await tester.tap(find.byTooltip('Edit PIN'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Field label'),
      'Door code',
    );
    await tester.tap(inDialog('Save'));
    await settle(tester);
    expect(find.widgetWithText(TextField, 'Door code'), findsOneWidget);

    await tester.tap(find.byTooltip('Edit Old question'));
    await settle(tester);
    await tester.tap(find.byTooltip('Delete Old question'));
    await settle(tester);
    expect(find.text('Old question'), findsNothing);

    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Custom field'));
    await settle(tester);
    expect(
      find.text('Use text fields for data like security questions.'),
      findsOneWidget,
    );
    await tester.tap(inDialog('Text'));
    await settle(tester);
    await tester.tap(find.text('Hidden').last);
    await settle(tester);
    expect(
      find.text('Use hidden fields for sensitive data like a password.'),
      findsOneWidget,
    );
    final add = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Add'),
    );
    expect(add.enabled, isFalse);
    await tester.enterText(
      find.widgetWithText(TextField, 'Field label'),
      'Recovery key',
    );
    await tester.pump();
    await tester.tap(inDialog('Add'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Recovery key'),
      'abcd-efgh',
    );

    final gesture = await tester.startGesture(
      tester.getCenter(find.byTooltip('Move Recovery key')),
    );
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await gesture.up();
    await settle(tester);
    await write(tester, find.text('Save'));

    final [item] = (await tester.runAsync(vaults.all.single.vault.items))!;
    final fields = item.cipher.fields;
    expect(
      [for (final field in fields) field.name],
      ['Recovery key', 'Door code', 'Remember me'],
    );
    expect(fields[0].type, FieldType.hidden);
    expect(fields[0].value, 'abcd-efgh');
    expect(fields[1].value, '4321');
    expect(fields[1].toJson()['futureKey'], 'kept');
    expect(fields[2].value, 'true');
    await close(tester);
  });

  testWidgets('creates a card from the new item menu on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    Future<void> pick(String dropdown, String option) async {
      final field = find.widgetWithText(
        DropdownButtonFormField<String>,
        dropdown,
      );
      await tester.ensureVisible(field);
      await tester.tap(field);
      await settle(tester);
      await tester.tap(find.text(option).last);
      await settle(tester);
    }

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    expect(find.text('Secure note'), findsOneWidget);
    await tester.tap(find.text('Card'));
    await settle(tester);
    expect(find.text('New card'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Username'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Bank card');
    await tester.enterText(
      find.widgetWithText(TextField, 'Cardholder name'),
      'Alice Martin',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Number'),
      '4242424242424242',
    );
    await pick('Brand', 'American Express');
    await pick('Expiration month', '04 (April)');
    await tester.enterText(
      find.widgetWithText(TextField, 'Expiration year'),
      '2030',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Security code'),
      '1234',
    );
    await write(tester, find.text('Save'));

    expect(find.text('Bank card'), findsNWidgets(2));
    expect(find.text('04 / 2030'), findsOneWidget);
    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final saved = items.singleWhere((item) => item.cipher.name == 'Bank card');
    expect(saved.cipher.type, CipherType.card);
    expect(saved.cipher.card!.toJson(), {
      'cardholderName': 'Alice Martin',
      'brand': 'Amex',
      'number': '4242424242424242',
      'expMonth': '4',
      'expYear': '2030',
      'code': '1234',
    });
    await close(tester);
  });

  testWidgets('edits a card, and keeps the brand and month as they were', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        Cipher(
          type: CipherType.card,
          name: 'Bank card',
          card: PaymentCard(
            brand: 'visa',
            number: '4242424242424242',
            expMonth: '04',
            expYear: '2030',
            code: '123',
          ),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('Bank card'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    expect(find.text('Edit item'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.enterText(
      find.widgetWithText(TextField, 'Security code'),
      '456',
    );
    await write(tester, find.text('Save'));

    final [item] = (await tester.runAsync(vaults.all.single.vault.items))!;
    final card = item.cipher.card!;
    expect(card.code, '456');
    expect(card.brand, 'visa');
    expect(card.expMonth, '04');
    await close(tester);
  });

  testWidgets('creates a secure note from its list on a phone, in French', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.scrollUntilVisible(
      find.text('Notes sécurisées'),
      100,
      scrollable: find
          .ancestor(of: find.text('Tous'), matching: find.byType(Scrollable))
          .first,
    );
    await settle(tester);
    await tester.tap(find.text('Notes sécurisées'));
    await settle(tester);
    await tester.tap(find.byTooltip('Nouvel élément'));
    await settle(tester);
    expect(find.text('Nouvelle note sécurisée'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Nom'), 'Wi-Fi');
    await tester.enterText(
      find.widgetWithText(TextField, 'Notes'),
      'Password on the box.',
    );
    await write(tester, find.text('Enregistrer'));

    expect(find.text('Password on the box.'), findsOneWidget);
    expect(find.text('Modifier'), findsOneWidget);
    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final saved = items.singleWhere((item) => item.cipher.name == 'Wi-Fi');
    expect(saved.cipher.type, CipherType.secureNote);
    expect(saved.cipher.secureNote!.type, SecureNoteType.generic);
    expect(saved.cipher.notes, 'Password on the box.');
    await close(tester);
  });

  testWidgets('asks before another item drops an edit on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Alarm code',
          secureNote: SecureNote(),
        ),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.tap(find.text('Alarm code'));
    await settle(tester);
    expect(find.text('Discard your changes?'), findsNothing);
    expect(find.text('Alarm code'), findsNWidgets(2));

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'correct horse',
    );
    await tester.tap(find.text('Alarm code'));
    await settle(tester);
    expect(find.text('Discard your changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await settle(tester);
    expect(find.text('Edit item'), findsOneWidget);
    expect(find.text('correct horse'), findsOneWidget);

    await tester.tap(find.text('Alarm code'));
    await settle(tester);
    await tester.tap(find.text('Discard'));
    await settle(tester);
    expect(find.text('Edit item'), findsNothing);
    expect(find.text('Alarm code'), findsNWidgets(2));
    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final saved = items.singleWhere((item) => item.cipher.name == 'GitHub');
    expect(saved.cipher.login!.password, 'Tr0ub4dor&3');

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'correct horse',
    );
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(find.text('Discard your changes?'), findsNothing);
    expect(find.text('Edit item'), findsNothing);
    await close(tester);
  });

  testWidgets('asks before the back button drops an edit on a phone', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Modifier'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Mot de passe'),
      'correct horse',
    );
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('Abandonner vos modifications ?'), findsOneWidget);
    await tester.tap(find.text('Continuer la modification'));
    await settle(tester);
    expect(find.text('Modifier l\'élément'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await settle(tester);
    await tester.tap(find.text('Abandonner'));
    await settle(tester);
    expect(find.text('Modifier l\'élément'), findsNothing);
    expect(find.text('Modifier'), findsOneWidget);
    await close(tester);
  });

  testWidgets('keeps an edit when the window widens, then narrows', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    final password = find.widgetWithText(TextField, 'Password');
    String typed() => tester.widget<TextField>(password).controller!.text;

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.enterText(password, 'correct horse');

    tester.view.physicalSize = const Size(1280, 800);
    await settle(tester);
    expect(find.text('Edit item'), findsOneWidget);
    expect(typed(), 'correct horse');

    tester.view.physicalSize = const Size(390, 844);
    await settle(tester);
    expect(find.text('Edit item'), findsOneWidget);
    expect(typed(), 'correct horse');
    await close(tester);
  });

  testWidgets(
    'keeps a copied password out of the preview of Android, and clears it',
    (tester) async {
      setScreen(tester, const Size(1280, 800));
      final copies = watchClipboard(tester);
      await open(tester, items: [github]);
      await tester.pumpWidget(
        SubmarineApp(
          vaults: vaults,
          lock: lock,
          appearance: appearance,
          clipboard: clipboard,
          screenCapture: screenCapture,
          mail: mail,
        ),
      );
      await settle(tester);
      Finder copyOf(String label) => find.descendant(
        of: find.ancestor(
          of: find.text(label),
          matching: find.byType(FieldTile),
        ),
        matching: find.byTooltip('Copy'),
      );

      await tester.tap(find.text('GitHub'));
      await settle(tester);
      await tester.tap(copyOf('Password'));
      await tester.tap(copyOf('Username'));
      await settle(tester);

      expect(copies, [
        {'text': 'Tr0ub4dor&3', 'sensitive': true, 'clearAfter': 30000},
        {'text': 'alice-dev', 'sensitive': false, 'clearAfter': null},
      ]);
      await close(tester);
    },
  );

  testWidgets('moves an item to the trash and back on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await openMenu(tester, find.byTooltip('More actions'));
    await write(tester, find.text('Move to trash'));

    expect(find.text('GitHub'), findsNothing);
    expect(find.text('Select an item to see it here.'), findsOneWidget);
    await tester.tap(find.text('Trash'));
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    expect(find.text('Edit'), findsNothing);
    await write(tester, find.text('Restore'));

    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('All items'));
    await settle(tester);
    expect(find.text('GitHub'), findsOneWidget);
    expect(vaults.all.single.items.single.cipher.isDeleted, isFalse);
    await close(tester);
  });

  testWidgets('deletes an item in the trash for good', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        Cipher.fromJson(github.toJson())..deletedDate = DateTime.utc(2026, 10),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('Trash'));
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await openMenu(tester, find.byTooltip('More actions'));
    await write(tester, find.text('Delete permanently'));
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(vaults.all.single.items, hasLength(1));

    await openMenu(tester, find.byTooltip('More actions'));
    await write(tester, find.text('Delete permanently'));
    expect(find.text('Delete this item permanently?'), findsOneWidget);
    await write(tester, find.text('Delete'));

    expect(find.text('GitHub'), findsNothing);
    expect(vaults.all.single.items, isEmpty);
    await close(tester);
  });

  testWidgets('moves an item to the trash and back on a phone, in French', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await openMenu(tester, find.byTooltip('Plus d\'actions'));
    await write(tester, find.text('Mettre à la corbeille'));

    expect(find.text('Tous les coffres'), findsOneWidget);
    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('Corbeille'));
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await write(tester, find.text('Restaurer'));

    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('Tous'));
    await settle(tester);
    expect(find.text('GitHub'), findsOneWidget);
    await close(tester);
  });

  testWidgets('trashes and deletes an item from its row on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await openRowMenu(tester, 'GitHub');
    expect(find.text('Add to favorites'), findsOneWidget);
    expect(find.text('Copy verification code'), findsNothing);
    await write(tester, find.text('Move to trash'));

    expect(find.text('GitHub'), findsNothing);
    expect(find.text('Select an item to see it here.'), findsOneWidget);
    await tester.tap(find.text('Trash'));
    await settle(tester);
    await openRowMenu(tester, 'GitHub');
    expect(find.text('Move to trash'), findsNothing);
    await write(tester, find.text('Delete permanently'));
    expect(find.text('Delete this item permanently?'), findsOneWidget);
    await write(tester, find.text('Delete'));

    expect(find.text('GitHub'), findsNothing);
    expect(vaults.all.single.items, isEmpty);
    await close(tester);
  });

  testWidgets('trashes and restores an item from its row on a phone', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await openRowMenu(tester, 'GitHub', longPress: true);
    await write(tester, find.text('Mettre à la corbeille'));

    expect(find.text('Tous les coffres'), findsOneWidget);
    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('Corbeille'));
    await settle(tester);
    await openRowMenu(tester, 'GitHub', longPress: true);
    await write(tester, find.text('Restaurer'));

    expect(find.text('GitHub'), findsNothing);
    await tester.tap(find.text('Tous'));
    await settle(tester);
    expect(find.text('GitHub'), findsOneWidget);
    await close(tester);
  });

  testWidgets('copies the username, the password and the code from a row', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final copies = watchClipboard(tester);
    await open(
      tester,
      items: [
        Cipher.fromJson(github.toJson())..login!.totp = 'JBSWY3DPEHPK3PXP',
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(find.byType(CopyButton), findsNothing);

    for (final copy in [
      'Copy username',
      'Copy password',
      'Copy verification code',
    ]) {
      await openRowMenu(tester, 'GitHub');
      await write(tester, find.text(copy));
    }

    expect(copies, [
      {'text': 'alice-dev', 'sensitive': false, 'clearAfter': null},
      {'text': 'Tr0ub4dor&3', 'sensitive': true, 'clearAfter': 30000},
      {
        'text': matches(RegExp(r'^\d{6}$')),
        'sensitive': true,
        'clearAfter': 30000,
      },
    ]);
    expect(find.text('Select an item to see it here.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('copies the password or the card number from a row on a phone', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    final copies = watchClipboard(tester);
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.card,
          name: 'Joint account card',
          card: PaymentCard(brand: 'Mastercard', number: '5555555555554444'),
        ),
        Cipher(type: CipherType.secureNote, name: 'Alarm code', notes: '1234'),
      ],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(find.text('Alarm code'), findsOneWidget);
    expect(find.byType(CopyButton), findsNWidgets(2));

    await write(tester, find.byTooltip('Copy password'));
    await write(tester, find.byTooltip('Copy number'));

    expect(copies, [
      {'text': 'Tr0ub4dor&3', 'sensitive': true, 'clearAfter': 30000},
      {'text': '5555555555554444', 'sensitive': true, 'clearAfter': 30000},
    ]);
    await close(tester);
  });

  testWidgets('marks an item as a favorite', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await write(tester, find.byTooltip('Add to favorites'));

    expect(find.byTooltip('Remove from favorites'), findsOneWidget);
    await tester.tap(find.text('Favorites'));
    await settle(tester);
    expect(find.text('GitHub'), findsNWidgets(2));
    await close(tester);
  });

  testWidgets('creates a login on a phone, in French', (tester) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Nouvel élément'));
    await settle(tester);
    await tester.tap(find.text('Identifiant'));
    await settle(tester);
    expect(find.text('Nouvel identifiant'), findsOneWidget);
    expect(find.text('Coffre'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, 'Nom'), 'Netflix');
    await write(tester, find.text('Enregistrer'));

    expect(find.text('Netflix'), findsOneWidget);
    expect(find.text('Modifier'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('Netflix'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    await close(tester);
  });

  testWidgets('generates a password with the options of its sheet', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    String generated() =>
        tester.widget<PasswordText>(find.byType(PasswordText)).value;
    Future<void> tapInSheet(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await settle(tester);
    }

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Netflix');
    await tester.tap(find.byTooltip('Generate a password'));
    await settle(tester);
    expect(find.text('Generator'), findsOneWidget);
    expect(generated(), matches(RegExp(r'^[A-Za-z0-9]{14}$')));

    await tapInSheet(find.text(r'!@#$%^&*'));
    await tapInSheet(find.byTooltip('Increase').first);
    final password = generated();
    expect(password, hasLength(15));
    expect(password, contains(RegExp(r'[!@#$%^&*]')));
    await tapInSheet(find.text('Use this password'));
    expect(find.text('Generator'), findsNothing);
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Password'))
          .controller!
          .text,
      password,
    );
    await write(tester, find.text('Save'));
    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final netflix = items.singleWhere((item) => item.cipher.name == 'Netflix');
    expect(netflix.cipher.login!.password, password);

    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.tap(find.byTooltip('Generate a password'));
    await settle(tester);
    expect(generated(), hasLength(15));
    expect(generated(), contains(RegExp(r'[!@#$%^&*]')));
    await tapInSheet(find.text('Passphrase'));
    expect(generated().split('-'), hasLength(6));
    await tapInSheet(find.text('Use this passphrase'));
    expect(saveEnabled(tester), isTrue);
    await close(tester);
  });

  testWidgets('generates a username and made-up details for a login', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    String generated() =>
        tester.widget<PasswordText>(find.byType(PasswordText)).value;
    String textOf(String label) => tester
        .widget<TextField>(find.widgetWithText(TextField, label))
        .controller!
        .text;
    final isoDate = matches(RegExp(r'^\d{4}-\d{2}-\d{2}$'));

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Forum');
    await tester.tap(find.byTooltip('Generate a username'));
    await settle(tester);
    expect(inDialog('Generate a username'), findsOneWidget);
    expect(generated(), matches(RegExp(r'^[a-z]+$')));
    await tester.tap(find.text('Capitalize'));
    await settle(tester);
    await tester.tap(find.text('Include a number'));
    await settle(tester);
    expect(generated(), matches(RegExp(r'^[A-Z][a-z]+[0-9]{4}$')));
    await tester.tap(inDialog('Cancel'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(textOf('Username'), isEmpty);
    await tester.tap(find.byTooltip('Generate a username'));
    await settle(tester);
    final username = generated();
    expect(username, matches(RegExp(r'^[A-Z][a-z]+[0-9]{4}$')));
    await tester.tap(find.text('Use this username'));
    await settle(tester);
    expect(textOf('Username'), username);
    await tester.tap(find.byTooltip('Generate a username'));
    await settle(tester);
    await tester.tapAt(const Offset(20, 20));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(textOf('Username'), username);

    await tester.tap(find.text('Add a field'));
    await settle(tester);
    expect(find.text('Custom field'), findsOneWidget);
    await tester.tap(find.text('First name'));
    await settle(tester);
    final firstName = textOf('First name');
    expect(firstName, isNotEmpty);
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Date of birth'));
    await settle(tester);
    expect(textOf('Date of birth'), isoDate);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(TextField, 'Date of birth'),
        matching: find.byTooltip('Regenerate'),
      ),
    );
    await tester.pump();
    final birthDate = textOf('Date of birth');
    expect(birthDate, isoDate);
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Phone'));
    await settle(tester);
    final phone = textOf('Phone');
    expect(phone, matches(RegExp(r'^\(\d{3}\) \d{3}-\d{4}$')));
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Custom field'));
    await settle(tester);
    expect(find.text('Field type'), findsOneWidget);
    await tester.tap(inDialog('Cancel'));
    await settle(tester);
    await write(tester, find.text('Save'));

    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final forum = items.singleWhere((item) => item.cipher.name == 'Forum');
    expect(forum.cipher.login!.username, username);
    expect(
      [for (final field in forum.cipher.fields) (field.name, field.value)],
      [
        ('First name', firstName),
        ('Date of birth', birthDate),
        ('Phone', phone),
      ],
    );

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Card'));
    await settle(tester);
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    expect(find.text('Field type'), findsOneWidget);
    await close(tester);
  });

  testWidgets('keeps the items in place from all vaults to one vault', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github], withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    expect(find.text('All vaults'), findsOneWidget);
    final withBadge = tester.getRect(find.text('GitHub'));
    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);

    expect(find.text('All vaults'), findsNothing);
    expect(tester.getRect(find.text('GitHub')), withBadge);
    await close(tester);
  });

  Finder nsecText() => find.byWidgetPredicate(
    (widget) => widget is Text && (widget.data?.startsWith('nsec1') ?? false),
  );

  testWidgets('gives a login an email address at the bridge of the settings', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    await open(tester, items: [github]);
    await startMailRelay(tester);
    await tester.runAsync(() => mail.setBridge('mail.example'));
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    String textOf(String label) => tester
        .widget<TextField>(find.widgetWithText(TextField, label))
        .controller!
        .text;
    String addressOf(String nsec) {
      final signer = const Bip340EventSignerFactory().create(
        privateKey: Nip19.decode(nsec),
      );
      return '${Nip19.encodePubKey(signer.getPublicKey())}@mail.example';
    }

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Forum');
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Email address'));
    await settle(tester);
    final address = textOf('Email');
    final key = textOf('Mailbox key');
    expect(address, addressOf(key));
    expect(
      find.descendant(
        of: find.widgetWithText(TextField, 'Email'),
        matching: find.byTooltip('Regenerate'),
      ),
      findsNothing,
    );
    // The inbox of the saved item would fetch on the clock of the test.
    await tester.runAsync(vaults.pauseSync);
    await write(tester, find.text('Save'));

    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final forum = items.singleWhere((item) => item.cipher.name == 'Forum');
    expect(
      [
        for (final field in forum.cipher.fields)
          (field.name, field.value, field.type),
      ],
      [
        ('Email', address, FieldType.text),
        ('Mailbox key', key, FieldType.hidden),
      ],
    );
    await close(tester);
  });

  testWidgets('gives a login a Nostr key of its own', (tester) async {
    setScreen(tester, const Size(1280, 1600));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    String textOf(String label) => tester
        .widget<TextField>(find.widgetWithText(TextField, label))
        .controller!
        .text;

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Relay');
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Nostr key'));
    await settle(tester);
    final npub = textOf('npub');
    final nsec = textOf('nsec');
    expect(
      Nip19.encodePubKey(
        const Bip340EventSignerFactory().derivePublicKey(Nip19.decode(nsec)),
      ),
      npub,
    );
    await write(tester, find.text('Save'));

    final items = (await tester.runAsync(vaults.all.single.vault.items))!;
    final relay = items.singleWhere((item) => item.cipher.name == 'Relay');
    expect(
      [
        for (final field in relay.cipher.fields)
          (field.name, field.value, field.type),
      ],
      [('npub', npub, FieldType.text), ('nsec', nsec, FieldType.hidden)],
    );
    await close(tester);
  });

  testWidgets('publishes the lists of a new email address with its item', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    await open(tester, items: [github]);
    final relay = await startMailRelay(tester);
    await tester.runAsync(() async {
      // Never reached: the inbox list goes to the relays of the NIP-65 list.
      await mail.setUrls(MailList.inbox, ['wss://inbox.example']);
      await mail.setUrls(MailList.servers, ['https://blossom.example']);
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Forum');
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Email address'));
    await settle(tester);
    final key = tester
        .widget<TextField>(find.widgetWithText(TextField, 'Mailbox key'))
        .controller!
        .text;
    final pubkey = const Bip340EventSignerFactory()
        .create(privateKey: Nip19.decode(key))
        .getPublicKey();
    // The inbox of the saved item would fetch on the clock of the test.
    await tester.runAsync(vaults.pauseSync);
    await write(tester, find.text('Save'));

    Future<List<Nip01Event>> lists() =>
        ndk.config.cache.loadEvents(pubKeys: [pubkey]);
    final published = (await tester.runAsync(lists))!;
    expect(
      {for (final event in published) event.kind: event.tags},
      {
        10002: [
          ['r', relay.url],
        ],
        10050: [
          ['relay', 'wss://inbox.example'],
        ],
        10063: [
          ['server', 'https://blossom.example'],
        ],
      },
    );
    await pumpUntil(tester, () => relay.received.length == 3);
    expect(
      {for (final event in relay.received) event['kind']},
      {10002, 10050, 10063},
    );

    await tester.runAsync(
      () => ndk.config.cache.removeEvents(pubKeys: [pubkey]),
    );
    await tester.tap(find.text('Edit'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Club');
    await write(tester, find.text('Save'));
    expect(find.text('Club'), findsWidgets);
    expect(await tester.runAsync(lists), isEmpty);
    await close(tester);
  });

  testWidgets('publishes nothing for an item the signer did not save', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    final signerApp = FakeSignerApp(tester);
    await open(
      tester,
      signer: SignerAppLogin(
        signerApp.signer.getPublicKey(),
        package: 'com.greenart7c3.nostrsigner',
      ),
    );
    final relay = await startMailRelay(tester);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Forum');
    await tester.tap(find.text('Add a field'));
    await settle(tester);
    await tester.tap(find.text('Email address'));
    await settle(tester);
    final key = tester
        .widget<TextField>(find.widgetWithText(TextField, 'Mailbox key'))
        .controller!
        .text;
    final pubkey = const Bip340EventSignerFactory()
        .create(privateKey: Nip19.decode(key))
        .getPublicKey();
    signerApp.hold = Completer();
    await write(tester, find.text('Save'));
    await tester.tap(find.byTooltip('1 request waits for your signer'));
    await settle(tester);
    await write(tester, inDialog('Cancel'));

    expect(find.widgetWithText(TextField, 'Mailbox key'), findsOneWidget);
    expect(
      await tester.runAsync(
        () => ndk.config.cache.loadEvents(pubKeys: [pubkey]),
      ),
      isEmpty,
    );
    expect(relay.received, isEmpty);
    await close(tester);
  });

  testWidgets('shows the inbox of an email address, and opens a message', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 1600));
    const factory = Bip340EventSignerFactory();
    final mailbox = generateMailbox('uid.ovh', signerFactory: factory);
    await open(
      tester,
      items: [
        Cipher(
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
        ),
      ],
    );
    final recipient = factory
        .create(privateKey: Nip19.decode(mailbox.key))
        .getPublicKey();
    final sender = factory.createWithNewKeyPair();
    final today = DateTime.now();
    final otherMonth = today.month == 1 ? DateTime.february : DateTime.january;
    await tester.runAsync(() async {
      final now = today.millisecondsSinceEpoch ~/ 1000;
      for (final rumor in [
        for (final (date, text) in [
          (DateTime(today.year, otherMonth, 15), 'This year'),
          (DateTime(2020, 11, 22), 'Years ago'),
        ])
          Nip01Event(
            pubKey: sender.getPublicKey(),
            kind: 14,
            tags: [
              ['p', recipient],
            ],
            content: text,
            createdAt: date.millisecondsSinceEpoch ~/ 1000,
          ),
        Nip01Event(
          pubKey: sender.getPublicKey(),
          kind: 1301,
          tags: const [],
          content:
              'From: Example Store <noreply@store.example>\r\n'
              'Subject: Your code\r\n'
              '\r\n'
              'Your code is 123456\r\n',
          createdAt: now - 60,
        ),
        Nip01Event(
          pubKey: sender.getPublicKey(),
          kind: 14,
          tags: [
            ['p', recipient],
          ],
          content: 'Did it arrive?',
          createdAt: now,
        ),
      ]) {
        await ndk.config.cache.saveEvent(
          await _giftWrap(rumor, sender, recipient),
        );
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('Shop'));
    await pumpUntil(tester, () => find.text('Your code').evaluate().isNotEmpty);

    expect(find.text('Inbox'), findsOneWidget);
    expect(find.text('Example Store'), findsOneWidget);
    expect(find.text('Did it arrive?'), findsOneWidget);
    expect(find.text(today.month == 1 ? 'Feb 15' : 'Jan 15'), findsOneWidget);
    expect(find.text('Nov 22, 2020'), findsOneWidget);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.text('Your code')));
    await settle(tester);
    final card = find.ancestor(
      of: find.text('Your code'),
      matching: find.byType(FieldCard),
    );
    expect(
      find.descendant(of: card, matching: find.byType(Material)).first,
      paints..rect(color: Theme.of(tester.element(card)).hoverColor),
    );
    await mouse.removePointer();

    await tester.runAsync(
      () async => ndk.config.cache.saveEvent(
        await _giftWrap(
          Nip01Event(
            pubKey: sender.getPublicKey(),
            kind: 14,
            tags: [
              ['p', recipient],
            ],
            content: 'Still there?',
          ),
          sender,
          recipient,
        ),
      ),
    );
    await tester.tap(find.byTooltip('Refresh'));
    await pumpUntil(
      tester,
      () => find.text('Still there?').evaluate().isNotEmpty,
    );
    expect(find.text('Still there?'), findsOneWidget);

    await tester.tap(find.text('Your code'));
    await settle(tester);
    expect(inDialog('Your code is 123456'), findsOneWidget);
    expect(inDialog('Example Store <noreply@store.example>'), findsOneWidget);
    await close(tester);
  });

  /// Opens a login whose mailbox holds the private [messages], the newest
  /// first, on this device alone.
  Future<Mailbox> openMailbox(
    WidgetTester tester,
    List<String> messages, {
    Size size = const Size(1280, 1000),
  }) async {
    setScreen(tester, size);
    const factory = Bip340EventSignerFactory();
    final mailbox = generateMailbox('uid.ovh', signerFactory: factory);
    await open(
      tester,
      items: [
        Cipher(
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
        ),
      ],
    );
    final signer = factory.create(privateKey: Nip19.decode(mailbox.key));
    final sender = factory.createWithNewKeyPair();
    await tester.runAsync(() async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final (index, text) in messages.indexed) {
        await ndk.config.cache.saveEvent(
          await _giftWrap(
            Nip01Event(
              pubKey: sender.getPublicKey(),
              kind: 14,
              tags: const [],
              content: text,
              createdAt: now - index * 60,
            ),
            sender,
            signer.getPublicKey(),
          ),
        );
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.text('Shop'));
    await pumpUntil(
      tester,
      () => find.text(messages.first).evaluate().isNotEmpty,
    );
    return Mailbox(ndk: ndk, signer: signer);
  }

  /// The texts of the messages [mailbox] still holds on this device.
  Future<List<String>> textsOf(WidgetTester tester, Mailbox mailbox) async => [
    for (final message in (await tester.runAsync(mailbox.messages))!)
      (message as DirectMessage).text,
  ];

  testWidgets('deletes a message from its row under the pointer, unless '
      'undone within 5 seconds', (tester) async {
    final mailbox = await openMailbox(tester, ['Newest', 'Oldest']);
    expect(silentTooltip('Delete'), findsNothing);
    final height = tester.getSize(find.byType(FieldCard).last).height;

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: tester.getCenter(find.text('Newest')));
    await settle(tester);
    expect(silentTooltip('Delete'), findsOneWidget);
    expect(tester.getSize(find.byType(FieldCard).last).height, height);

    await tester.tap(silentTooltip('Delete'));
    await tester.pump();
    expect(find.text('Newest'), findsNothing);
    expect(find.text('Message deleted'), findsOneWidget);
    expect(find.text('Oldest'), findsOneWidget);
    expect(tester.getSize(find.byType(FieldCard).last).height, height);

    await tester.tap(find.text('Undo'));
    await tester.pump(const Duration(seconds: 6));
    expect(find.text('Newest'), findsOneWidget);
    expect(find.text('Message deleted'), findsNothing);
    expect(await textsOf(tester, mailbox), ['Newest', 'Oldest']);

    await mouse.moveTo(tester.getCenter(find.text('Oldest')));
    await settle(tester);
    await tester.tap(silentTooltip('Delete'));
    await tester.pump(const Duration(seconds: 4));
    expect(await textsOf(tester, mailbox), ['Newest', 'Oldest']);
    await tester.pump(const Duration(seconds: 1));
    await pumpUntil(
      tester,
      () => find.text('Message deleted').evaluate().isEmpty,
    );
    expect(find.text('Newest'), findsOneWidget);
    expect(await textsOf(tester, mailbox), ['Newest']);
    await close(tester);
  });

  testWidgets(
    'deletes a message with a swipe, or from its menu, on a phone',
    (tester) async {
      await openMailbox(tester, [
        'Newest',
        'Oldest',
      ], size: const Size(390, 844));
      await tester.ensureVisible(find.text('Oldest'));
      await settle(tester);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(find.text('Newest')));
      await settle(tester);
      await mouse.down(tester.getCenter(find.text('Newest')));
      await mouse.moveBy(const Offset(-300, 0));
      await mouse.up();
      await mouse.removePointer();
      await settle(tester);
      expect(find.text('Message deleted'), findsNothing);

      await tester.drag(find.text('Newest'), const Offset(-300, 0));
      await settle(tester);
      expect(find.text('Newest'), findsNothing);
      expect(find.text('Message deleted'), findsOneWidget);

      await tester.longPress(find.text('Oldest'));
      await settle(tester);
      await tester.tap(find.text('Delete'));
      await settle(tester);
      expect(find.text('Message deleted'), findsNWidgets(2));
      await close(tester);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
    }),
  );

  testWidgets('deletes an open message, at once when the inbox closes', (
    tester,
  ) async {
    final mailbox = await openMailbox(tester, ['Newest', 'Oldest']);

    await tester.tap(find.text('Newest'));
    await settle(tester);
    await tester.tap(find.byTooltip('Delete'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('Message deleted'), findsOneWidget);
    expect(await textsOf(tester, mailbox), ['Newest', 'Oldest']);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(await textsOf(tester, mailbox), ['Oldest']);
    await close(tester);
  });

  testWidgets('shows the key of a vault in its settings on a phone', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Coffres'));
    await settle(tester);
    await tester.tap(find.byTooltip('Réglages du coffre'));
    await settle(tester);

    expect(find.text('Réglages du coffre'), findsOneWidget);
    expect(nsecText(), findsNothing);
    await tester.ensureVisible(find.byTooltip('Afficher'));
    await settle(tester);
    await tester.tap(find.byTooltip('Afficher'));
    await settle(tester);
    final nsec = tester.widget<Text>(nsecText());
    expect(
      vaults.all.single.record.login,
      isA<KeyLogin>().having(
        (login) => login.privateKey,
        'key',
        parseVaultKey(nsec.data!),
      ),
    );

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('Réglages du coffre'), findsNothing);
    expect(find.text('Tous les coffres'), findsOneWidget);
    await close(tester);
  });

  testWidgets('names the signer holding the key of a vault in its settings', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final pubkey = const Bip340EventSignerFactory().generateKeyPair().$2;
    await open(
      tester,
      signer: SignerAppLogin(pubkey, package: 'com.greenart7c3.nostrsigner'),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Signed'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);

    expect(vaults.all.single.pubkey, pubkey);
    expect(
      vaults.all.single.record.login,
      isA<SignerAppLogin>().having(
        (login) => login.package,
        'package',
        'com.greenart7c3.nostrsigner',
      ),
    );
    expect(find.text('Signer app'), findsOneWidget);
    expect(
      find.text(
        'Holds the vault key, which never enters Submarine. On another '
        'device, open the vault the same way.',
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('Show'), findsNothing);
    await close(tester);
  });

  testWidgets('asks the signer to open a vault at each launch, if told so', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final signerApp = FakeSignerApp(tester);
    await open(
      tester,
      signer: SignerAppLogin(
        signerApp.signer.getPublicKey(),
        package: 'com.greenart7c3.nostrsigner',
      ),
      signerKey: signerApp.signer,
      signedItems: [github],
    );
    Widget app() => SubmarineApp(
      vaults: vaults,
      lock: lock,
      appearance: appearance,
      clipboard: clipboard,
      screenCapture: screenCapture,
      mail: mail,
    );
    await tester.pumpWidget(app());
    await settle(tester);
    expect(signerApp.decryptions, 1);

    await tester.tap(find.byTooltip('Signed'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    const askSigner = 'Ask the signer at each launch';
    expect(tester.widget<Switch>(settingsSwitch(askSigner)).value, isFalse);
    expect(
      find.text(
        'Off, a key kept on this device reads the vault even when the signer '
        'is out of reach. On, the vault stays closed until the signer opens '
        'it.',
      ),
      findsOneWidget,
    );
    final plainKey = vaults.all.single.record.cacheKey;

    await write(tester, settingsSwitch(askSigner));

    expect(tester.widget<Switch>(settingsSwitch(askSigner)).value, isTrue);
    final [saved] = await savedVaults();
    expect(saved['cacheKeySealed'], isTrue);
    expect(saved['cacheKey'], isNot(plainKey));

    signerApp.hold = Completer();
    await restart(tester);
    await tester.pumpWidget(app());
    await settle(tester);
    await tester.tap(find.byTooltip('Signed'));
    await settle(tester);

    expect(find.text('GitHub'), findsNothing);
    const waiting = '1 request waits for your signer';
    await tester.tap(find.byTooltip(waiting));
    await settle(tester);
    expect(inDialog('Waiting for your signer'), findsOneWidget);
    expect(inDialog('Signed'), findsOneWidget);
    expect(inDialog('Open the vault'), findsOneWidget);

    await write(tester, inDialog('Cancel'));

    expect(find.byType(Dialog), findsNothing);
    expect(find.byTooltip(waiting), findsNothing);
    expect(find.text('GitHub'), findsNothing);
    expect(
      find.text('The signer did not open this vault. Sync to ask it again.'),
      findsOneWidget,
    );
    expect(find.text('Signer did not open the vault'), findsWidgets);

    signerApp.hold = null;
    await write(tester, find.byTooltip('Sync now').first);

    expect(find.text('GitHub'), findsWidgets);
    // The key twice, but never the item again.
    expect(signerApp.decryptions, 3);
    await close(tester);
  });

  testWidgets('shows what a vault opened before while its signer waits', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final signerApp = FakeSignerApp(tester);
    await open(
      tester,
      signer: SignerAppLogin(
        signerApp.signer.getPublicKey(),
        package: 'com.greenart7c3.nostrsigner',
      ),
      signerKey: signerApp.signer,
      signedItems: [github],
    );
    // What another device published meanwhile, synced in.
    await tester.runAsync(
      () => Vault(
        ndk: ndk,
        signer: signerApp.signer,
        relays: const [],
      ).createItem(Cipher(type: CipherType.secureNote, name: 'Wi-Fi')),
    );
    signerApp.hold = Completer();
    Widget app() => SubmarineApp(
      vaults: vaults,
      lock: lock,
      appearance: appearance,
      clipboard: clipboard,
      screenCapture: screenCapture,
      mail: mail,
    );

    await restart(tester);
    await tester.pumpWidget(app());
    await settle(tester);
    await tester.tap(find.byTooltip('Signed'));
    await settle(tester);

    const waiting = '1 request waits for your signer';
    expect(find.text('GitHub'), findsWidgets);
    expect(find.text('Wi-Fi'), findsNothing);
    expect(find.byTooltip(waiting), findsOneWidget);

    await tester.runAsync(() async {
      signerApp.hold!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);

    expect(find.text('Wi-Fi'), findsWidgets);
    expect(find.byTooltip(waiting), findsNothing);
    expect(signerApp.decryptions, 2);
    await close(tester);
  });

  testWidgets('cancels from a phone what the signer waits for', (tester) async {
    setScreen(tester, const Size(390, 844));
    final signerApp = FakeSignerApp(tester);
    await open(
      tester,
      signer: SignerAppLogin(
        signerApp.signer.getPublicKey(),
        package: 'com.greenart7c3.nostrsigner',
      ),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.byTooltip('Vaults'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    const askSigner = 'Ask the signer at each launch';
    const waiting = '1 request waits for your signer';
    expect(find.text(waiting), findsNothing);

    signerApp.hold = Completer();
    await tester.ensureVisible(settingsSwitch(askSigner));
    await settle(tester);
    await write(tester, settingsSwitch(askSigner));

    expect(find.text(waiting), findsOneWidget);
    await tester.tap(find.text(waiting));
    await settle(tester);
    expect(find.text('Waiting for your signer'), findsOneWidget);
    expect(find.text('Lock the vault behind the signer'), findsOneWidget);

    await write(tester, find.text('Cancel all'));

    expect(find.text('Waiting for your signer'), findsNothing);
    expect(find.text(waiting), findsNothing);
    expect(tester.widget<Switch>(settingsSwitch(askSigner)).value, isFalse);
    expect(find.text('The signer refused or failed.'), findsNothing);
    expect(vaults.all.single.record.cacheKeySealed, isFalse);
    await close(tester);
  });

  testWidgets('gives a vault saved before the cache a key, and keeps it', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({
      'vaults': jsonEncode([
        {
          'privateKey': const Bip340EventSignerFactory().generateKeyPair().$1,
          'name': 'Personal',
          'color': VaultColor.blue.color.toARGB32(),
        },
      ]),
    });

    final key = await DeviceKeyStorage().create();
    final [first] = await VaultStorage().read(key);
    final [again] = await VaultStorage().read(key);

    expect(again.cacheKey, first.cacheKey);
    expect(again.cacheKeySealed, isFalse);
  });

  testWidgets('encrypts the vaults saved in clear before, with a new key', (
    tester,
  ) async {
    final record = VaultRecord(
      login: KeyLogin(const Bip340EventSignerFactory().generateKeyPair().$1),
      name: 'Personal',
      color: VaultColor.blue.color,
    );
    FlutterSecureStorage.setMockInitialValues({
      'vaults': jsonEncode([record.toJson()]),
    });

    final key = await DeviceKeyStorage().create();
    final [read] = await VaultStorage().read(key);
    final saved = (await const FlutterSecureStorage().read(key: 'vaults'))!;

    expect(read.toJson(), record.toJson());
    expect(saved, startsWith('2.'));
    expect(jsonDecode((await key.decryptString(saved))!), [record.toJson()]);
    expect((await DeviceKeyStorage().read())!.bytes, key.bytes);
  });

  testWidgets('leaves the vaults alone when the key does not open them', (
    tester,
  ) async {
    final encrypted = await SymmetricCryptoKey.generate().encryptString('[]');
    FlutterSecureStorage.setMockInitialValues({'vaults': encrypted});

    await expectLater(
      VaultStorage().read(await DeviceKeyStorage().create()),
      throwsA(isA<VaultsUnreadableException>()),
    );
    expect(await const FlutterSecureStorage().read(key: 'vaults'), encrypted);
  });

  testWidgets('opens a vault with a key encrypted with a password', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    // The test vector of NIP-49.
    const ncryptsec =
        'ncryptsec1qgg9947rlpvqu76pj5ecreduf9jxhselq2nae2kghhvd5g7dgjtcxfqtd67p9m0w57lspw8gsq6yphnm8623nsl8xn9j4jdzz84zm3frztj3z7s35vpzmqf6ksu8r89qk5z2zxfmu5gv8th8wclt0h4p';
    final keyField = find.widgetWithText(TextField, 'Vault key');
    final passwordField = find.widgetWithText(TextField, 'Key password');
    final openButton = find.widgetWithText(FilledButton, 'Open');
    const notAKey = 'This is not a vault key.';
    const badBunker = 'This bunker address lacks a relay or a secret.';
    const wrongPassword = 'This password does not open the key.';

    await tester.tap(find.text('Open a vault'));
    await settle(tester);
    expect(passwordField, findsNothing);
    expect(find.text('Nostr Connect'), findsNothing);
    await tester.tap(find.text('Other ways to open it'));
    await settle(tester);
    expect(find.text('Nostr Connect'), findsOneWidget);
    await tester.tap(find.text('Other ways to open it'));
    await settle(tester);
    expect(find.text('Nostr Connect'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Work');
    await tester.enterText(keyField, Nip19.encodePubKey('ab' * 32));
    await tester.tap(openButton);
    await settle(tester);
    expect(find.text(notAKey), findsOneWidget);

    await tester.enterText(
      keyField,
      'bunker://${'ab' * 32}?relay=wss://relay.example.com',
    );
    await tapUntil(
      tester,
      openButton,
      () => find.text(badBunker).evaluate().isNotEmpty,
    );
    expect(find.text(badBunker), findsOneWidget);

    await tester.enterText(keyField, ncryptsec);
    await tester.pump();
    await tester.enterText(passwordField, 'nostr ');
    await tapUntil(
      tester,
      openButton,
      () => find.text(wrongPassword).evaluate().isNotEmpty,
    );
    expect(find.text(wrongPassword), findsOneWidget);
    expect(vaults.isEmpty, isTrue);

    await tester.enterText(passwordField, 'nostr');
    await tapUntil(tester, openButton, () => !vaults.isEmpty);

    expect(vaults.all.single.name, 'Work');
    expect(
      vaults.all.single.record.login,
      isA<KeyLogin>().having(
        (login) => login.privateKey,
        'key',
        '3501454135014541350145413501453fefb02227e449e57cf4d3a3ce05378683',
      ),
    );
    expect(find.text('Save the vault key'), findsNothing);
    await close(tester);
  });

  testWidgets('renames and recolors a vault in its settings on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    Future<Map<String, dynamic>> saved() async =>
        (await savedVaults()).single as Map<String, dynamic>;

    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    expect(find.text('Vault settings'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Home');
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);
    expect(find.byTooltip('Home'), findsOneWidget);
    expect((await saved())['name'], 'Home');

    await write(
      tester,
      find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == 'Green',
      ),
    );
    expect((await saved())['color'], VaultColor.green.color.toARGB32());

    await tester.enterText(find.widgetWithText(TextField, 'Name'), ' ');
    await settle(tester);
    expect(find.text('Give the vault a name.'), findsOneWidget);
    expect((await saved())['name'], 'Home');

    await tester.tap(find.byTooltip('Home'));
    await settle(tester);
    expect(find.text('Vault settings'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    await close(tester);
  });

  testWidgets('exports a vault key encrypted with a passphrase', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final copies = watchClipboard(tester);
    await open(tester, withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    await tester.tap(settingsButton('Encrypted key', 'Export'));
    await settle(tester);
    expect(find.text('Export the encrypted key'), findsOneWidget);
    await tester.tap(find.text('Generate a passphrase'));
    await settle(tester);
    final passphrase = tester
        .widget<TextField>(find.widgetWithText(TextField, 'Key password'))
        .controller!
        .text;
    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Encrypt the key'),
      () => ncryptsecText().evaluate().isNotEmpty,
    );

    final ncryptsec = tester.widget<Text>(ncryptsecText()).data!;
    expect(
      await tester.runAsync(() => decryptVaultKey(ncryptsec, passphrase)),
      (vaults.all.single.record.login as KeyLogin).privateKey,
    );
    await tester.tap(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byTooltip('Copy'),
      ),
    );
    await settle(tester);
    expect(copies, [
      {'text': ncryptsec, 'sensitive': false, 'clearAfter': null},
    ]);
    await tester.tap(find.text('Done'));
    await settle(tester);
    expect(find.text('Export the encrypted key'), findsNothing);
    await close(tester);
  });

  testWidgets('removes a vault from the device in its settings on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github], withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    final personal = vaults.all.first.pubkey;
    Future<List<Nip01Event>> events() => ndk.config.cache.loadEvents(
      tags: {
        'p': [personal],
      },
    );
    Future<Map<String, String>> versions() =>
        SembastVersionStore(database, personal).read();
    expect(await tester.runAsync(events), isNotEmpty);
    expect(await tester.runAsync(versions), isNotEmpty);

    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    final remove = find.widgetWithText(OutlinedButton, 'Remove');
    await tester.ensureVisible(remove);
    await settle(tester);
    await tester.tap(remove);
    await settle(tester);
    expect(find.text('Remove Personal from this device?'), findsOneWidget);
    expect(
      inDialog(
        'Keep its key first: without it, you cannot open the vault again.',
      ),
      findsOneWidget,
    );
    await tester.tap(inDialog('Cancel'));
    await settle(tester);
    expect(vaults.all, hasLength(2));

    await tester.tap(remove);
    await settle(tester);
    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Remove'),
      () => find.text('All vaults').evaluate().isNotEmpty,
    );
    expect(find.byTooltip('Personal'), findsNothing);
    expect(find.text('GitHub'), findsNothing);
    expect([for (final vault in vaults.all) vault.name], ['Family']);
    expect(
      [for (final vault in await savedVaults()) vault['name']],
      ['Family'],
    );
    expect(await tester.runAsync(events), isEmpty);
    expect(await tester.runAsync(versions), isEmpty);
    await close(tester);
  });

  testWidgets('tells the relays that refused to delete a vault', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final erasing = _EmptyRelay();
    final refusing = _EmptyRelay()
      ..refusal = (kind: 62, reason: 'blocked: kind 62 not allowed');
    await startRelays(tester, [erasing, refusing]);
    await open(
      tester,
      items: [github],
      withFamily: true,
      relays: [erasing.url, refusing.url],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    final delete = find.widgetWithText(OutlinedButton, 'Delete');
    await tester.ensureVisible(delete);
    await settle(tester);
    await tester.tap(delete);
    await settle(tester);
    await tester.enterText(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      ),
      'Personal',
    );
    await settle(tester);

    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Delete'),
      () => find.text('Vault deleted').evaluate().isNotEmpty,
    );

    expect(find.byTooltip('Personal'), findsNothing);
    expect(inDialog(refusing.url), findsOneWidget);
    expect(inDialog('Request refused'), findsOneWidget);
    expect(inDialog('blocked: kind 62 not allowed'), findsOneWidget);
    expect(inDialog(erasing.url), findsOneWidget);
    expect(inDialog('Request accepted'), findsOneWidget);
    await tester.tap(inDialog('Close'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('All vaults'), findsWidgets);
    await close(tester);
  });

  testWidgets('keeps a vault whose deletion is cancelled at the signer', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    final signerApp = FakeSignerApp(tester);
    await open(
      tester,
      signer: SignerAppLogin(
        signerApp.signer.getPublicKey(),
        package: 'com.greenart7c3.nostrsigner',
      ),
      relays: [relay.url],
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.byTooltip('Signed'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    final delete = find.widgetWithText(OutlinedButton, 'Delete');
    await tester.ensureVisible(delete);
    await settle(tester);
    await tester.tap(delete);
    await settle(tester);
    await tester.enterText(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      ),
      'Signed',
    );
    await settle(tester);
    signerApp.hold = Completer();

    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Delete'),
      () => inDialog('1 request waits for your signer').evaluate().isNotEmpty,
    );

    expect(inDialog('Deleting "Signed"'), findsOneWidget);
    final closeButton = find.widgetWithText(FilledButton, 'Close');
    expect(tester.widget<FilledButton>(closeButton).onPressed, isNull);
    await write(tester, inDialog('Cancel'));

    expect(find.byType(Dialog), findsNothing);
    expect([for (final vault in vaults.all) vault.name], ['Signed']);
    expect([
      for (final event in relay.received) event['kind'],
    ], isNot(contains(62)));
    await close(tester);
  });

  testWidgets('sends the lists of an address saved offline once restarted', (
    tester,
  ) async {
    final relay = _EmptyRelay();
    const factory = Bip340EventSignerFactory();
    final mailbox = generateMailbox('uid.ovh', signerFactory: factory);
    final shop = Cipher(
      type: CipherType.login,
      name: 'Shop',
      login: Login(username: mailbox.address),
      fields: [
        Field(name: 'Mailbox key', value: mailbox.key, type: FieldType.hidden),
      ],
    );
    await startRelays(tester, [relay]);
    relay.silent = true;
    await open(tester, items: [shop]);
    await tester.runAsync(
      () => publishMailboxLists(
        ndk,
        mailbox.key,
        relays: [relay.url],
        inboxRelays: [relay.url],
        blossomServers: const [],
        indexers: const [],
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    expect(relay.received, isEmpty);

    relay.silent = false;
    await restart(tester);

    await tester.runAsync(() async {
      while (relay.received.length < 3) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect([
      for (final event in relay.received) event['kind'],
    ], unorderedEquals([10002, 10050, 10063]));
    await close(tester);
  });

  testWidgets('deletes a vault for good in its settings, its addresses too', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    const factory = Bip340EventSignerFactory();
    final mailbox = generateMailbox('uid.ovh', signerFactory: factory);
    final shop = Cipher(
      type: CipherType.login,
      name: 'Shop',
      login: Login(username: mailbox.address),
      fields: [
        Field(name: 'Mailbox key', value: mailbox.key, type: FieldType.hidden),
      ],
    );
    await open(
      tester,
      items: [github, shop],
      withFamily: true,
      relays: [relay.url],
    );
    await tester.runAsync(
      () => publishMailboxLists(
        ndk,
        mailbox.key,
        relays: [relay.url],
        inboxRelays: [relay.url],
        blossomServers: const [],
        indexers: const [],
      ),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    final personal = vaults.all.first.pubkey;
    final mailboxPubkey = factory
        .create(privateKey: Nip19.decode(mailbox.key))
        .getPublicKey();

    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    final delete = find.widgetWithText(OutlinedButton, 'Delete');
    await tester.ensureVisible(delete);
    await settle(tester);
    await tester.tap(delete);
    await settle(tester);
    expect(find.text('Delete "Personal" for good?'), findsOneWidget);
    final confirm = find.widgetWithText(FilledButton, 'Delete');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    final name = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(name, 'Persona');
    await settle(tester);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.enterText(name, 'Personal');
    await tester.tap(inDialog('Also delete its email address'));
    await settle(tester);

    await tapUntil(
      tester,
      confirm,
      () => find.text('Vault deleted').evaluate().isNotEmpty,
    );
    expect(inDialog('Relays of the vault'), findsOneWidget);
    expect(inDialog(mailbox.address), findsOneWidget);
    expect(inDialog('Request accepted'), findsNWidgets(2));
    await tester.tap(inDialog('Close'));
    await settle(tester);
    expect(find.text('All vaults'), findsWidgets);
    expect(find.byTooltip('Personal'), findsNothing);
    expect([for (final vault in vaults.all) vault.name], ['Family']);
    expect(
      {
        for (final event in relay.received)
          if (event['kind'] == 62) event['pubkey']: event['tags'],
      },
      {
        personal: [
          ['relay', 'ALL_RELAYS'],
        ],
        mailboxPubkey: [
          ['relay', 'ALL_RELAYS'],
        ],
      },
    );
    await close(tester);
  });

  testWidgets('changes the relays of a vault in its settings on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final first = _EmptyRelay();
    final second = _EmptyRelay();
    await startRelays(tester, [first, second]);
    await open(tester, withFamily: true, relays: [first.url]);
    final family = vaults.all.single;
    await tester.runAsync(() async {
      while (!family.relaysEditable) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    Finder relayRow(String url) => find.widgetWithText(SettingsTile, url);
    Finder inRow(String url, Finder finder) =>
        find.descendant(of: relayRow(url), matching: finder);
    int relayLists(_EmptyRelay relay) =>
        relay.received.where((event) => event['kind'] == 10002).length;

    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    expect(relayRow(first.url), findsNothing);
    await tester.ensureVisible(find.text('Relays'));
    await settle(tester);
    expect(find.text('1 of 1 connected'), findsOneWidget);
    await tester.tap(find.text('Relays'));
    await settle(tester);
    expect(inRow(first.url, find.text('Connected')), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    final rowHeight = tester.getSize(relayRow(first.url)).height;

    await tester.tap(inRow(first.url, find.byTooltip('Remove this relay')));
    await settle(tester);
    expect(inRow(first.url, find.text('Removed')), findsOneWidget);
    expect(tester.getSize(relayRow(first.url)).height, rowHeight);
    expect(find.text('The vault needs at least one relay.'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.tap(inRow(first.url, find.byTooltip('Keep this relay')));
    await settle(tester);
    expect(saveEnabled(tester), isFalse);

    await tester.tap(find.text('Add a relay'));
    await settle(tester);
    final address = find.widgetWithText(TextField, 'Relay address');
    for (final invalid in ['https://relay.example.com', 'dadazd']) {
      await tester.enterText(address, invalid);
      await tester.tap(inDialog('Add'));
      await settle(tester);
      expect(find.text('This is not a relay address.'), findsOneWidget);
    }
    await tester.enterText(address, first.url);
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.text('This relay is already in the list.'), findsOneWidget);
    await tester.enterText(address, second.url);
    await tester.tap(
      find.descendant(of: find.byType(Dialog), matching: find.byType(Switch)),
    );
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(inRow(second.url, find.text('New')), findsOneWidget);
    expect(inRow(second.url, find.text('Private')), findsOneWidget);
    await tester.tap(inRow(first.url, find.byTooltip('Remove this relay')));
    await settle(tester);
    expect(family.relayList?.urls, {first.url});
    expect(relayLists(first), 0);

    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(family.relayList?.public, isEmpty);
    expect(family.relayList?.private.keys, [second.url]);
    expect(relayRow(first.url), findsNothing);
    expect(inRow(second.url, find.text('Private')), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.runAsync(() async {
      while (relayLists(first) == 0 || relayLists(second) == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(relayLists(first), 1);
    expect(relayLists(second), 1);

    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(find.text('Vault settings'), findsOneWidget);
    expect(relayRow(second.url), findsNothing);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('keeps the page still as a removal is undone', (tester) async {
    setScreen(tester, const Size(1280, 800));
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    await open(tester, withFamily: true, relays: [relay.url]);
    final family = vaults.all.single;
    await tester.runAsync(() async {
      while (!family.serversEditable || family.serverList == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    final row = find.widgetWithText(
      SettingsTile,
      defaultVaultBlossomServers.last.substring(8),
    );

    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('File servers'));
    await settle(tester);
    await tester.tap(find.text('File servers'));
    await settle(tester);
    await tester.ensureVisible(row);
    await settle(tester);
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Remove this server')),
    );
    await settle(tester);
    await tester.ensureVisible(find.text('Add a server'));
    await settle(tester);
    final position = tester.getTopLeft(row);

    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Keep this server')),
    );
    await settle(tester);
    expect(tester.getTopLeft(row), position);
    expect(saveEnabled(tester), isFalse);
    await close(tester);
  });

  testWidgets('keeps the relay draft when the window widens, then narrows', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    await open(tester, withFamily: true, relays: [relay.url]);
    final family = vaults.all.single;
    await tester.runAsync(() async {
      while (!family.relaysEditable) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    final row = find.widgetWithText(SettingsTile, relay.url);

    await tester.tap(find.byTooltip('Vaults'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Relays'));
    await settle(tester);
    await tester.tap(find.text('Relays'));
    await settle(tester);
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Remove this relay')),
    );
    await settle(tester);
    expect(find.byTooltip('Removed'), findsOneWidget);
    bool cancelEnabled() => tester
        .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
        .enabled;

    tester.view.physicalSize = const Size(1280, 800);
    await settle(tester);
    expect(find.text('Removed'), findsOneWidget);
    expect(cancelEnabled(), isTrue);

    tester.view.physicalSize = const Size(390, 844);
    await settle(tester);
    expect(find.byTooltip('Removed'), findsOneWidget);
    expect(cancelEnabled(), isTrue);
    await close(tester);
  });

  testWidgets(
    'syncs a vault in full from its settings, and tells who is left',
    (tester) async {
      setScreen(tester, const Size(1280, 800));
      final serving = _EmptyRelay();
      final closing = _EmptyRelay(closing: 'blocked: not here');
      await startRelays(tester, [serving, closing]);
      await open(tester, items: [github], relays: [serving.url, closing.url]);
      final personal = vaults.all.single;
      await tester.pumpWidget(
        SubmarineApp(
          vaults: vaults,
          lock: lock,
          appearance: appearance,
          clipboard: clipboard,
          screenCapture: screenCapture,
          mail: mail,
        ),
      );
      await settle(tester);
      Finder inRow(String url, Finder finder) => find.descendant(
        of: find.widgetWithText(SettingsTile, url),
        matching: finder,
      );
      int wraps(_EmptyRelay relay) =>
          relay.received.where((event) => event['kind'] == 1059).length;
      Future<void> reconcile() async {
        await tester.ensureVisible(find.text('Start'));
        await settle(tester);
        final before = personal.leftOut;
        await tester.runAsync(() async {
          await tester.tap(find.text('Start'));
          while (personal.reconciling || personal.leftOut == before) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await settle(tester);
      }

      Future<void> openRelays() async {
        await tester.ensureVisible(find.text('Relays'));
        await settle(tester);
        await tester.tap(find.text('Relays'));
        await settle(tester);
      }

      await tester.tap(find.byTooltip('Personal'));
      await settle(tester);
      await tester.tap(find.byTooltip('Vault settings'));
      await settle(tester);
      expect(find.text('Full sync'), findsOneWidget);
      expect(wraps(serving), 0);

      await reconcile();
      expect(wraps(serving), 1);
      expect(wraps(closing), 0);
      expect(find.text('1 relay is still out of sync.'), findsOneWidget);
      await openRelays();
      expect(
        inRow(closing.url, find.text('Out of sync: closed: blocked: not here')),
        findsOneWidget,
      );
      expect(
        inRow(serving.url, find.textContaining('Out of sync')),
        findsNothing,
      );
      await tester.tap(find.byTooltip('Back'));
      await settle(tester);

      closing.closing = null;
      await reconcile();
      expect(wraps(closing), 1);
      expect(find.text('Every relay holds the whole vault.'), findsOneWidget);
      await openRelays();
      expect(find.textContaining('Out of sync'), findsNothing);
      await close(tester);
    },
  );

  testWidgets('changes the servers of a vault in its settings', (tester) async {
    setScreen(tester, const Size(1280, 800));
    final relay = _EmptyRelay();
    await startRelays(tester, [relay]);
    await open(tester, withFamily: true, relays: [relay.url]);
    final family = vaults.all.single;
    await tester.runAsync(() async {
      while (!family.serversEditable || family.serverList == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    Finder serverRow(String host) => find.widgetWithText(SettingsTile, host);
    Finder inRow(String host, Finder finder) =>
        find.descendant(of: serverRow(host), matching: finder);

    await tester.tap(find.byTooltip('Family'));
    await settle(tester);
    await tester.tap(find.byTooltip('Vault settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('File servers'));
    await settle(tester);
    expect(
      find.text('${defaultVaultBlossomServers.length} servers'),
      findsOneWidget,
    );
    await tester.tap(find.text('File servers'));
    await settle(tester);
    await tester.ensureVisible(find.text('Add a server'));
    await settle(tester);
    for (final server in defaultVaultBlossomServers) {
      expect(serverRow(server.substring(8)), findsOneWidget);
    }
    expect(saveEnabled(tester), isFalse);

    await tester.tap(
      inRow('nostr.download', find.byTooltip('Remove this server')),
    );
    await settle(tester);
    expect(inRow('nostr.download', find.text('Removed')), findsOneWidget);
    await tester.tap(find.text('Add a server'));
    await settle(tester);
    final address = find.widgetWithText(TextField, 'Server address');
    for (final invalid in ['wss://relay.example.com', 'dadazd']) {
      await tester.enterText(address, invalid);
      await tester.tap(inDialog('Add'));
      await settle(tester);
      expect(find.text('This is not a server address.'), findsOneWidget);
    }
    await tester.enterText(address, 'Blossom.nmail.li/');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.text('This server is already in the list.'), findsOneWidget);
    await tester.enterText(address, 'files.alice.example');
    await tester.tap(
      find.descendant(of: find.byType(Dialog), matching: find.byType(Switch)),
    );
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(inRow('files.alice.example', find.text('New')), findsOneWidget);
    expect(inRow('files.alice.example', find.text('Private')), findsOneWidget);

    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(family.serverList?.public, [
      for (final server in defaultVaultBlossomServers)
        if (server != 'https://nostr.download') server,
    ]);
    expect(family.serverList?.private, ['https://files.alice.example']);
    expect(serverRow('nostr.download'), findsNothing);
    expect(inRow('files.alice.example', find.text('Private')), findsOneWidget);
    expect(saveEnabled(tester), isFalse);

    expect(find.byTooltip('Move files.alice.example'), findsNothing);
    await tester.ensureVisible(serverRow('files.alice.example'));
    await settle(tester);
    await dragBy(tester, find.byTooltip('Move blossom.jumble.social'), 120);
    expect(
      tester.getTopLeft(serverRow('blossom.jumble.social')).dy,
      lessThan(tester.getTopLeft(serverRow('files.alice.example')).dy),
    );
    expect(saveEnabled(tester), isFalse);
    await tester.ensureVisible(serverRow('blossom.nmail.li'));
    await settle(tester);
    await dragBy(
      tester,
      find.byTooltip('Move blossom.ditto.pub'),
      tester.getTopLeft(serverRow('blossom.nmail.li')).dy -
          tester.getTopLeft(serverRow('blossom.ditto.pub')).dy -
          10,
    );
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(family.serverList?.public, [
      'https://blossom.ditto.pub',
      for (final server in defaultVaultBlossomServers)
        if (server != 'https://nostr.download' &&
            server != 'https://blossom.ditto.pub')
          server,
    ]);
    expect(family.serverList?.private, ['https://files.alice.example']);
    await tester.runAsync(() async {
      while (!relay.received.any((event) => event['kind'] == 10063)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await close(tester);
  });

  testWidgets('lists the vaults in the settings on a phone, in French', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github], withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('Réglages'));
    await settle(tester);
    expect(find.text('Personal'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(
      find.text(Nip19.encodePubKey(vaults.all.last.pubkey)),
      findsOneWidget,
    );

    await tester.tap(find.text('Family'));
    await settle(tester);
    expect(find.text('Réglages du coffre'), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('Réglages du coffre'), findsNothing);
    expect(find.text('Sécurité'), findsOneWidget);

    await tester.tap(find.text('Ajouter un coffre'));
    await settle(tester);
    expect(find.text('Créer un coffre'), findsOneWidget);
    await close(tester);
  });

  testWidgets('imports a Bitwarden export into the vault of choice', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github], withFamily: true);
    FilePickerPlatform.instance = FakeFilePicker()
      ..picked = FakeFile(
        'bitwarden_export.json',
        jsonEncode({
          'encrypted': false,
          'folders': [],
          'items': [
            {
              'id': 'bitwarden-id',
              'organizationId': null,
              'folderId': null,
              'type': 1,
              'name': 'Freebox',
              'login': {'username': 'freebox', 'password': 'hunter2'},
              'collectionIds': null,
            },
            {
              'type': 2,
              'name': 'Alarm code',
              'notes': '1234',
              'secureNote': {'type': 0},
            },
          ],
        }),
      );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Import'));
    await settle(tester);

    await write(tester, find.text('Import'));
    expect(
      find.text('2 items found in bitwarden_export.json.'),
      findsOneWidget,
    );
    await tester.tap(inDialog('Personal'));
    await settle(tester);
    await tester.tap(find.text('Family').last);
    await settle(tester);
    final family = vaults.all.last;
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Import'));
      while (family.items.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await settle(tester);

    expect(find.text('2 items imported into Family.'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await settle(tester);
    expect(find.text('2 items imported into Family.'), findsNothing);
    expect(
      [for (final item in family.items) item.cipher.name],
      ['Alarm code', 'Freebox'],
    );
    expect(family.items.last.cipher.login!.password, 'hunter2');
    expect(family.items.last.cipher.toJson(), isNot(contains('id')));
    expect(vaults.all.first.items, hasLength(1));
    await close(tester);
  });

  testWidgets('says why a file cannot be imported, in French', (tester) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(tester, items: [github]);
    final picker = FakeFilePicker();
    FilePickerPlatform.instance = picker;
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.text('Réglages'));
    await settle(tester);
    await tester.ensureVisible(find.text('Importer'));
    await settle(tester);
    const encrypted =
        "Cet export est restreint à votre compte Bitwarden, et seul Bitwarden "
        "peut l'ouvrir. Exportez à nouveau votre coffre depuis Bitwarden, "
        'protégé par mot de passe ou au format .json.';

    picker.picked = FakeFile(
      'bitwarden_encrypted_export.json',
      jsonEncode({
        'encrypted': true,
        'encKeyValidation_DO_NOT_EDIT': '2.abc|def|ghi',
        'folders': [],
        'items': [],
      }),
    );
    await write(tester, find.text('Importer'));
    expect(find.text(encrypted), findsOneWidget);

    picker.picked = FakeFile('passwords.json', 'name,url,username,password');
    await write(tester, find.text('Importer'));
    expect(find.text(encrypted), findsNothing);
    expect(
      find.text("Ce fichier n'est pas un export JSON de Bitwarden."),
      findsOneWidget,
    );
    expect(vaults.all.single.items, hasLength(1));
    await close(tester);
  });

  testWidgets('exports a vault of choice, without its trash', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [
        github,
        Cipher(
          type: CipherType.secureNote,
          name: 'Old note',
          deletedDate: DateTime.utc(2026, 10),
        ),
      ],
      withFamily: true,
    );
    final picker = FakeFilePicker();
    FilePickerPlatform.instance = picker;
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Export'));
    await settle(tester);
    bool exportEnabled() => tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Export'))
        .enabled;

    await tester.tap(find.text('Export'));
    await settle(tester);
    expect(find.text('1 item. The trash is left out.'), findsOneWidget);
    await tester.tap(inDialog('Personal'));
    await settle(tester);
    await tester.tap(find.text('Family').last);
    await settle(tester);
    expect(find.text('This vault has no items to export.'), findsOneWidget);
    expect(exportEnabled(), isFalse);

    await tester.tap(inDialog('Family'));
    await settle(tester);
    await tester.tap(find.text('Personal').last);
    await settle(tester);
    expect(exportEnabled(), isTrue);
    await tester.tap(
      find.descendant(of: find.byType(Dialog), matching: find.byType(Switch)),
    );
    await settle(tester);
    expect(find.widgetWithText(TextField, 'File password'), findsNothing);
    expect(
      find.text(
        'The file is not encrypted. Do not send it by email, and delete it '
        'once you are done with it.',
      ),
      findsOneWidget,
    );
    await write(tester, find.widgetWithText(FilledButton, 'Export'));

    expect(find.text('1 item. The trash is left out.'), findsNothing);
    expect(
      picker.savedName,
      matches(RegExp(r'^submarine_export_\d{14}\.json$')),
    );
    final [cipher] = parseBitwardenExport(utf8.decode(picker.savedBytes!));
    expect(cipher.name, 'GitHub');
    expect(cipher.login!.password, 'Tr0ub4dor&3');
    await close(tester);
  });

  testWidgets('exports a vault protected by a password, then imports it', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github], withFamily: true);
    final picker = FakeFilePicker();
    FilePickerPlatform.instance = picker;
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Export'));
    await settle(tester);
    final exportButton = find.widgetWithText(FilledButton, 'Export');
    final filePassword = find.widgetWithText(TextField, 'File password');
    final confirmation = find.widgetWithText(
      TextField,
      'Confirm the file password',
    );
    final openButton = find.widgetWithText(FilledButton, 'Open');
    const wrongPassword = 'This password does not open the file.';

    await tester.tap(find.text('Export'));
    await settle(tester);
    await tester.tap(exportButton);
    await settle(tester);
    expect(find.text('Choose a password.'), findsOneWidget);
    await tester.enterText(filePassword, 'hunter2');
    await tester.enterText(confirmation, 'hunter3');
    await tester.tap(exportButton);
    await settle(tester);
    expect(find.text('The passwords do not match.'), findsOneWidget);
    await tester.enterText(confirmation, 'hunter2');
    await tapUntil(tester, exportButton, () => picker.savedBytes != null);

    expect(
      picker.savedName,
      matches(RegExp(r'^submarine_encrypted_export_\d{14}\.json$')),
    );
    final saved = utf8.decode(picker.savedBytes!);
    expect(jsonDecode(saved), containsPair('passwordProtected', true));
    expect(saved, isNot(contains('Tr0ub4dor&3')));

    picker.picked = FakeFile(picker.savedName!, saved);
    await write(tester, find.text('Import'));
    expect(
      find.text(
        'This export is protected by a password. Enter it to open the file.',
      ),
      findsOneWidget,
    );
    await tester.enterText(filePassword, 'hunter3');
    await tapUntil(
      tester,
      openButton,
      () => find.text(wrongPassword).evaluate().isNotEmpty,
    );
    expect(find.text(wrongPassword), findsOneWidget);
    await tester.enterText(filePassword, 'hunter2');
    await tapUntil(
      tester,
      openButton,
      () => find.textContaining('found in').evaluate().isNotEmpty,
    );
    expect(find.text('1 item found in ${picker.savedName}.'), findsOneWidget);

    await tester.tap(inDialog('Personal'));
    await settle(tester);
    await tester.tap(find.text('Family').last);
    await settle(tester);
    final family = vaults.all.last;
    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Import'),
      () => family.items.isNotEmpty,
    );
    expect(find.text('1 item imported into Family.'), findsOneWidget);
    expect(family.items.single.cipher.login!.password, 'Tr0ub4dor&3');
    await close(tester);
  });

  testWidgets('turns the lock on in the settings, then locks from the rail', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(find.byTooltip('Lock (Ctrl+L)'), findsNothing);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    expect(find.text('Lock after'), findsNothing);
    await tester.tap(settingsSwitch('Unlock with biometrics'));
    await settle(tester);
    expect(deviceAuth.asked, 1);
    expect(find.text('5 minutes'), findsOneWidget);
    expect((await LockSettings.read()).enabled, isTrue);

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    expect(deviceAuth.asked, 1);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    expect(find.text('Security'), findsNothing);

    await unlockWith(tester, find.text('Unlock'));
    expect(find.text('Your vaults are locked.'), findsNothing);
    expect(find.text('Security'), findsOneWidget);

    await tester.tap(settingsSwitch('Unlock with biometrics'));
    await settle(tester);
    expect(find.byTooltip('Lock (Ctrl+L)'), findsNothing);
    expect((await LockSettings.read()).enabled, isFalse);
    await close(tester);
  });

  testWidgets('locks from Ctrl+L on a desktop, even while typing', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(enabled: true),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await unlockWith(tester, find.text('Unlock'));

    await tester.enterText(find.byType(TextField), 'git');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('keeps the lock off on a device without a screen lock', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    deviceAuth.available = false;
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    expect(
      tester.widget<Switch>(settingsSwitch('Unlock with biometrics')).onChanged,
      isNull,
    );
    expect(
      find.text('Set up a screen lock on this device first.'),
      findsOneWidget,
    );
    await close(tester);
  });

  testWidgets('locks after five minutes without use, and asks only on a tap', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(enabled: true),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    expect(find.text('GitHub'), findsNothing);
    expect(deviceAuth.asked, 0);

    await unlockWith(tester, find.text('Unlock'));
    expect(find.text('GitHub'), findsOneWidget);

    await tester.pump(const Duration(minutes: 4));
    await tester.tap(find.text('GitHub'));
    await tester.pump(const Duration(minutes: 4));
    expect(find.text('Your vaults are locked.'), findsNothing);

    // The user works in another app, then focuses the window back.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(minutes: 1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    expect(deviceAuth.asked, 1);
    await close(tester);
  });

  testWidgets('locks as soon as it leaves the screen on a phone, in French', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844), locale: const Locale('fr'));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(
        enabled: true,
        timeout: LockTimeout.immediately,
      ),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await unlockWith(tester, find.text('Déverrouiller'));
    expect(find.text('GitHub'), findsOneWidget);

    await tester.tap(find.byTooltip('Verrouiller'));
    await settle(tester);
    expect(find.text('Vos coffres sont verrouillés.'), findsOneWidget);

    await unlockWith(tester, find.text('Déverrouiller'));
    expect(find.text('GitHub'), findsOneWidget);

    void moveTo(List<AppLifecycleState> states) {
      for (final state in states) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
    }

    final asked = deviceAuth.asked;
    moveTo([AppLifecycleState.inactive, AppLifecycleState.hidden]);
    // No frame gets drawn while the app is hidden.
    expect(lock.locked, isTrue);
    moveTo([AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await settle(tester);
    expect(find.text('Vos coffres sont verrouillés.'), findsOneWidget);
    expect(deviceAuth.asked, asked);
    await close(tester);
  });

  testWidgets('closes the vaults while locked, and opens them again', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(enabled: true),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(vaults.closed, isTrue);

    await unlockWith(tester, find.text('Unlock'));
    final pubkey = vaults.all.single.pubkey;
    expect(ndk.accounts.accounts, contains(pubkey));
    expect(find.text('GitHub'), findsOneWidget);

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    expect(vaults.closed, isTrue);
    expect(vaults.all, isEmpty);
    expect(ndk.accounts.accounts, isNot(contains(pubkey)));

    await unlockWith(tester, find.text('Unlock'));
    expect(vaults.all.single.pubkey, pubkey);
    expect(find.text('GitHub'), findsOneWidget);
    await close(tester);
  });

  testWidgets('keeps an item edit through the lock on a desktop', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(enabled: true),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await unlockWith(tester, find.text('Unlock'));
    await tester.tap(find.text('GitHub'));
    await settle(tester);
    await tester.tap(find.text('Edit'));
    await settle(tester);
    final passwordField = find.widgetWithText(TextField, 'Password');
    await tester.enterText(passwordField, 'correct horse');
    await tester.pump();

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    await unlockWith(tester, find.text('Unlock'));

    expect(find.text('Edit item'), findsOneWidget);
    expect(
      tester.widget<TextField>(passwordField).controller!.text,
      'correct horse',
    );
    await tester.tap(find.text('Save'));
    String? saved() => vaults.all.single.items.single.cipher.login!.password;
    await pumpUntil(tester, () => saved() == 'correct horse');
    expect(saved(), 'correct horse');
    expect(vaults.all.single.items.single.hasConflict, isFalse);
    await close(tester);
  });

  testWidgets('sets a lock password, then unlocks with it only', (
    tester,
  ) async {
    // Without announcements, as on Android 16, the error is a live region.
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures();
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    expect(find.text('Lock after'), findsNothing);

    await tester.tap(find.text('Set up'));
    await settle(tester);
    final password = find.widgetWithText(TextField, 'Lock password');
    final confirmation = find.widgetWithText(TextField, 'Confirm the password');
    final save = find.widgetWithText(FilledButton, 'Save');
    await tester.enterText(password, 'too short');
    await tester.tap(save);
    await settle(tester);
    expect(find.text('At least 12 characters.'), findsOneWidget);
    await tester.enterText(password, 'correct horse battery');
    await tester.enterText(confirmation, 'correct horse batter');
    await tester.tap(save);
    await settle(tester);
    expect(find.text('The passwords do not match.'), findsOneWidget);

    await tester.tap(find.text('Generate a passphrase'));
    await tester.pump();
    final generated = tester.widget<TextField>(password).controller!.text;
    expect(generated.split('-'), hasLength(6));
    expect(tester.widget<TextField>(confirmation).controller!.text, generated);
    expect(tester.widget<TextField>(password).obscureText, isFalse);

    await tester.enterText(password, 'correct horse battery');
    await tester.enterText(confirmation, 'correct horse battery');
    await tapUntil(tester, save, () => lock.hasPassword);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('Lock after'), findsOneWidget);
    const storage = FlutterSecureStorage();
    expect(await storage.read(key: 'vaultsKey'), isNull);
    expect(await storage.read(key: 'vaultsKeyProtected'), isNotNull);

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    final lockField = find.widgetWithText(TextField, 'Lock password');
    await tester.enterText(lockField, 'correct horse batter');
    await tapUntil(
      tester,
      find.text('Unlock'),
      () => find.text('This is not the lock password.').evaluate().isNotEmpty,
    );
    expect(
      tester.getSemantics(find.text('This is not the lock password.')),
      isSemantics(isLiveRegion: true),
    );
    expect(lock.locked, isTrue);

    await tester.enterText(lockField, 'correct horse battery');
    await tapUntil(
      tester,
      find.text('Unlock'),
      () => !lock.locked && vaults.all.every((vault) => vault.loaded),
    );
    expect(find.text('Security'), findsOneWidget);

    await restart(tester);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(find.text('Your vaults are locked.'), findsOneWidget);
    expect(lockField, findsOneWidget);
    expect(find.text('Unlock with biometrics'), findsNothing);
    expect(vaults.closed, isTrue);
    await close(tester);
  });

  testWidgets('unlocks with biometrics instead of the lock password', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await setLockPassword(tester, 'correct horse battery');
    const storage = FlutterSecureStorage();

    await tester.tap(settingsSwitch('Unlock with biometrics'));
    await settle(tester);
    expect(lock.biometrics, isTrue);
    expect(await storage.read(key: 'vaultsKey'), isNotNull);
    expect(
      find.text('Instead of typing the lock password, which keeps working.'),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    expect(find.widgetWithText(TextField, 'Lock password'), findsOneWidget);
    await unlockWith(tester, find.text('Unlock with biometrics'));
    expect(lock.locked, isFalse);
    expect(find.text('Security'), findsOneWidget);

    await tester.tap(settingsSwitch('Unlock with biometrics'));
    await settle(tester);
    expect(lock.biometrics, isFalse);
    expect(lock.enabled, isTrue);
    expect(await storage.read(key: 'vaultsKey'), isNull);
    await close(tester);
  });

  testWidgets('changes the lock password, then removes it', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await setLockPassword(tester, 'correct horse battery');
    final current = find.widgetWithText(TextField, 'Current password');
    const wrong = 'This is not the lock password.';

    await tester.tap(settingsButton('Lock password', 'Change'));
    await settle(tester);
    await tester.enterText(current, 'correct horse batter');
    await tester.enterText(
      find.widgetWithText(TextField, 'New password'),
      'staple tremor gallery',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Confirm the password'),
      'staple tremor gallery',
    );
    final save = find.widgetWithText(FilledButton, 'Save');
    await tapUntil(tester, save, () => find.text(wrong).evaluate().isNotEmpty);
    expect(find.text(wrong), findsOneWidget);
    await tester.enterText(current, 'correct horse battery');
    await tapUntil(tester, save, () => find.byType(Dialog).evaluate().isEmpty);

    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Lock password'),
      'staple tremor gallery',
    );
    await tapUntil(
      tester,
      find.text('Unlock'),
      () => !lock.locked && vaults.all.every((vault) => vault.loaded),
    );
    expect(lock.locked, isFalse);

    await tester.tap(find.text('Remove'));
    await settle(tester);
    await tester.enterText(current, 'staple tremor gallery');
    await tapUntil(
      tester,
      find.widgetWithText(FilledButton, 'Remove'),
      () => !lock.hasPassword,
    );
    expect(lock.enabled, isFalse);
    expect(find.byTooltip('Lock (Ctrl+L)'), findsNothing);
    expect(find.text('Lock after'), findsNothing);
    const storage = FlutterSecureStorage();
    expect(await storage.read(key: 'vaultsKey'), isNotNull);
    expect(await storage.read(key: 'vaultsKeyProtected'), isNull);
    await close(tester);
  });

  testWidgets('removes the vaults from the device for a forgotten password', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await setLockPassword(tester, 'correct horse battery');
    await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
    await settle(tester);

    await tester.tap(find.text('Forgot the password?'));
    await settle(tester);
    expect(find.text('Remove the vaults from this device?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(lock.locked, isTrue);

    await tester.tap(find.text('Forgot the password?'));
    await settle(tester);
    await tapUntil(tester, find.text('Remove the vaults'), () => !lock.locked);
    expect(find.text('Create a vault'), findsOneWidget);
    expect(vaults.isEmpty, isTrue);
    expect(lock.enabled, isFalse);
    const storage = FlutterSecureStorage();
    expect(await storage.read(key: 'vaults'), isNull);
    expect(await storage.read(key: 'vaultsKeyProtected'), isNull);
    expect(await storage.read(key: 'vaultsKey'), isNotNull);
    expect(await tester.runAsync(() => ndk.config.cache.loadEvents()), isEmpty);
    await close(tester);
  });

  testWidgets('offers the lock password only on Linux', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(silentTooltip('Settings'));
    await settle(tester);

    expect(find.text('Lock password'), findsOneWidget);
    expect(find.text('Unlock with biometrics'), findsNothing);
    await close(tester);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('stays locked when the key of the device does not open them', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(
      tester,
      items: [github],
      lockSettings: const LockSettings(enabled: true),
    );
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    const storage = FlutterSecureStorage();
    final saved = await storage.read(key: 'vaults');
    await storage.write(
      key: 'vaultsKey',
      value: base64.encode(SymmetricCryptoKey.generate().bytes),
    );

    await write(tester, find.text('Unlock'));

    expect(find.text('Your vaults could not be read.'), findsOneWidget);
    expect(lock.locked, isTrue);
    expect(vaults.closed, isTrue);
    expect(await storage.read(key: 'vaults'), saved);
    await close(tester);
  });

  testWidgets('switches to the dark theme in the settings, and keeps it', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    Brightness brightness() =>
        Theme.of(tester.element(find.text('Theme'))).brightness;

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Theme'));
    await settle(tester);
    expect(brightness(), Brightness.light);

    await tester.tap(find.text('Dark'));
    await settle(tester);
    expect(brightness(), Brightness.dark);
    await tester.runAsync(() async {
      expect((await Appearance.load()).themeMode, ThemeMode.dark);
    });

    await tester.tap(
      find.descendant(
        of: find.byType(SegmentedButton<ThemeMode>),
        matching: find.text('System'),
      ),
    );
    await settle(tester);
    expect(brightness(), Brightness.light);
    await close(tester);
  });

  testWidgets('switches to French in the settings, and keeps it', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.byTooltip('Language'));
    await settle(tester);
    await tester.tap(find.byTooltip('Language'));
    await settle(tester);
    await tester.tap(find.text('Français'));
    await settle(tester);
    expect(find.text('Réglages'), findsWidgets);
    await tester.runAsync(() async {
      expect((await Appearance.load()).locale, const Locale('fr'));
    });

    await tester.tap(find.byTooltip('Langue'));
    await settle(tester);
    await tester.tap(
      find.descendant(
        of: find.byType(PopupMenuItem<Locale>),
        matching: find.text('Système'),
      ),
    );
    await settle(tester);
    expect(find.text('Settings'), findsWidgets);
    await tester.runAsync(() async {
      expect((await Appearance.load()).locale, isNull);
    });
    await close(tester);
  });

  testWidgets('changes the email bridge in the settings, and keeps it', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Email bridge'));
    await settle(tester);
    expect(find.text('New email addresses end with @uid.ovh'), findsOneWidget);

    await tester.tap(settingsButton('Email bridge', 'Change'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'https://mail.example');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('This is not a domain.'), findsOneWidget);

    await tester.enterText(find.byType(TextField), ' @Mail.Example ');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(
      find.text('New email addresses end with @mail.example'),
      findsOneWidget,
    );
    await tester.runAsync(() async {
      expect((await MailSettings.load()).bridge, 'mail.example');
    });

    await tester.tap(settingsButton('Email bridge', 'Change'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('New email addresses end with @uid.ovh'), findsOneWidget);
    await tester.runAsync(() async {
      expect(
        await const FlutterSecureStorage().read(key: 'mailBridge'),
        isNull,
      );
    });
    await close(tester);
  });

  testWidgets('changes the relays of new email addresses, and keeps them', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    Finder row(String host) => find.widgetWithText(SettingsTile, host);
    Finder inRow(String host, Finder finder) =>
        find.descendant(of: row(host), matching: finder);
    Future<void> back() async {
      await tester.tap(find.byType(BackButton));
      await settle(tester);
    }

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Inbox relays'));
    await settle(tester);
    expect(find.text('relay.nmail.li, auth.nostr1.com'), findsOneWidget);
    expect(
      find.text('relay.nmail.li, nostr-01.yakihonne.com, relay.primal.net'),
      findsOneWidget,
    );

    await tester.tap(find.text('Inbox relays'));
    await settle(tester);
    expect(find.byType(Dialog), findsNothing);
    expect(saveEnabled(tester), isFalse);
    await tester.tap(find.text('Add a relay'));
    await settle(tester);
    expect(
      find.descendant(of: find.byType(Dialog), matching: find.byType(Switch)),
      findsNothing,
    );
    final address = find.widgetWithText(TextField, 'Relay address');
    await tester.enterText(address, 'not a relay');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.text('This is not a relay address.'), findsOneWidget);
    await tester.enterText(address, 'relay.nmail.li');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.text('This relay is already in the list.'), findsOneWidget);
    await tester.enterText(address, 'relay.example.com');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(inRow('relay.example.com', find.byTooltip('New')), findsOneWidget);

    await tester.tap(
      inRow('auth.nostr1.com', find.byTooltip('Remove this relay')),
    );
    await settle(tester);
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(row('auth.nostr1.com'), findsNothing);
    expect(saveEnabled(tester), isFalse);
    await tester.runAsync(() async {
      expect((await MailSettings.load()).urls(MailList.inbox), [
        'wss://relay.nmail.li',
        'wss://relay.example.com',
      ]);
    });
    await back();
    expect(find.text('relay.nmail.li, relay.example.com'), findsOneWidget);

    await tester.tap(find.text('Inbox relays'));
    await settle(tester);
    for (final host in ['relay.nmail.li', 'relay.example.com']) {
      await tester.tap(inRow(host, find.byTooltip('Remove this relay')));
      await settle(tester);
    }
    expect(find.text('New addresses need at least one relay.'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.tap(find.text('Reset'));
    await settle(tester);
    expect(inRow('relay.nmail.li', find.byTooltip('Removed')), findsNothing);
    expect(inRow('relay.example.com', find.byTooltip('Removed')), findsOne);
    expect(inRow('auth.nostr1.com', find.byTooltip('New')), findsOneWidget);
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Reset'))
          .enabled,
      isFalse,
    );
    await back();
    expect(find.text('relay.nmail.li, auth.nostr1.com'), findsOneWidget);
    await tester.runAsync(() async {
      expect(
        await const FlutterSecureStorage().read(key: 'mailInboxRelays'),
        isNull,
      );
    });
    await close(tester);
  });

  testWidgets('changes the servers of the large emails of new addresses', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    await tester.ensureVisible(find.text('Servers for large emails'));
    await settle(tester);
    expect(
      find.text('blossom.nmail.li, blossom.yakihonne.com, blossom.ditto.pub'),
      findsOneWidget,
    );

    await tester.tap(find.text('Servers for large emails'));
    await settle(tester);
    await tester.tap(find.text('Add a server'));
    await settle(tester);
    final address = find.widgetWithText(TextField, 'Server address');
    await tester.enterText(address, 'not a server');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    expect(find.text('This is not a server address.'), findsOneWidget);
    await tester.enterText(address, 'blossom.example.com/');
    await tester.tap(inDialog('Add'));
    await settle(tester);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(SettingsTile, 'blossom.ditto.pub'),
        matching: find.byTooltip('Remove this server'),
      ),
    );
    await settle(tester);
    expect(find.text('Removed'), findsOneWidget);
    expect(find.text('New'), findsOneWidget);
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    await tester.runAsync(() async {
      expect((await MailSettings.load()).urls(MailList.servers), [
        'https://blossom.nmail.li',
        'https://blossom.yakihonne.com',
        'https://blossom.example.com',
      ]);
    });

    await dragBy(
      tester,
      find.byTooltip('Move blossom.example.com'),
      tester
              .getTopLeft(find.widgetWithText(SettingsTile, 'blossom.nmail.li'))
              .dy -
          tester
              .getTopLeft(
                find.widgetWithText(SettingsTile, 'blossom.example.com'),
              )
              .dy -
          10,
    );
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    await tester.runAsync(() async {
      expect((await MailSettings.load()).urls(MailList.servers), [
        'https://blossom.example.com',
        'https://blossom.nmail.li',
        'https://blossom.yakihonne.com',
      ]);
    });
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(
      find.text('blossom.example.com, blossom.nmail.li, blossom.yakihonne.com'),
      findsOneWidget,
    );

    await tester.tap(find.text('Servers for large emails'));
    await settle(tester);
    await tester.tap(find.text('Reset'));
    await settle(tester);
    await write(tester, find.widgetWithText(FilledButton, 'Save'));
    await tester.runAsync(() async {
      expect(
        await const FlutterSecureStorage().read(key: 'mailBlossomServers'),
        isNull,
      );
    });
    await close(tester);
  });

  testWidgets('blocks screen capture until the settings allow it', (
    tester,
  ) async {
    setScreen(tester, const Size(1280, 800));
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('submarine/screen_capture');
    final allowed = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      allowed.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    expect(allowed, isEmpty);

    await tester.tap(silentTooltip('Settings'));
    await settle(tester);
    final toggle = settingsSwitch('Allow screen capture');
    expect(tester.widget<Switch>(toggle).value, isFalse);

    await tester.tap(toggle);
    await settle(tester);
    expect(tester.widget<Switch>(toggle).value, isTrue);
    expect(allowed, [true]);
    await tester.runAsync(() async {
      expect((await ScreenCapture.load()).allowed, isTrue);
    });
    expect(allowed, [true, true]);
    await close(tester);
  });

  testWidgets(
    'clears a copied password after the delay of the settings on Linux',
    (tester) async {
      setScreen(tester, const Size(1280, 800));
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        switch (call.method) {
          case 'Clipboard.setData':
            copied = (call.arguments as Map)['text'] as String;
          case 'Clipboard.getData':
            return {'text': copied};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await open(tester, items: [github]);
      await tester.pumpWidget(
        SubmarineApp(
          vaults: vaults,
          lock: lock,
          appearance: appearance,
          clipboard: clipboard,
          screenCapture: screenCapture,
          mail: mail,
        ),
      );
      await settle(tester);
      Finder copyOf(String label) => find.descendant(
        of: find.ancestor(
          of: find.text(label),
          matching: find.byType(FieldTile),
        ),
        matching: find.byTooltip('Copy'),
      );

      await tester.tap(silentTooltip('Settings'));
      await settle(tester);
      await tester.tap(find.text('30 seconds'));
      await settle(tester);
      await tester.tap(find.text('10 seconds'));
      await settle(tester);
      await tester.runAsync(() async {
        expect(
          (await AppClipboard.load()).timeout,
          ClipboardTimeout.tenSeconds,
        );
      });

      await tester.tap(find.byTooltip('Personal'));
      await settle(tester);
      await tester.tap(find.text('GitHub'));
      await settle(tester);
      await tester.tap(copyOf('Password'));
      await tester.pump(const Duration(seconds: 9));
      expect(copied, 'Tr0ub4dor&3');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(copied, '');

      await tester.tap(copyOf('Password'));
      await tester.pump();
      await tester.tap(copyOf('Username'));
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      expect(copied, 'alice-dev');
      await close(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('goes from tab to tab on a phone, each where it was left', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github], withFamily: true);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Vaults'));
    await settle(tester);
    await tester.tap(find.text('Family'));
    await settle(tester);
    expect(find.text('Family'), findsOneWidget);

    await tester.tap(find.text('Generator'));
    await settle(tester);
    expect(find.text('Passphrase'), findsOneWidget);
    expect(find.text('Family'), findsNothing);

    await tester.tap(find.text('Settings'));
    await settle(tester);
    expect(find.text('Security'), findsOneWidget);

    await tester.tap(find.text('Vault'));
    await settle(tester);
    expect(find.text('Family'), findsOneWidget);

    await tester.tap(find.text('Settings'));
    await settle(tester);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('Security'), findsNothing);
    expect(find.text('Family'), findsOneWidget);
    await close(tester);
  });

  testWidgets('opens the generator from the rail on a desktop', (tester) async {
    setScreen(tester, const Size(1280, 800));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Generator'));
    await settle(tester);
    expect(find.text('Passphrase'), findsOneWidget);
    expect(find.text('GitHub'), findsNothing);
    expect(find.byType(NavigationBar), findsNothing);

    await tester.tap(find.byTooltip('Personal'));
    await settle(tester);
    expect(find.text('GitHub'), findsOneWidget);
    await close(tester);
  });

  testWidgets('shares the options of the generator tab with its sheet', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('Generator'));
    await settle(tester);
    expect(find.text('Number of words'), findsNothing);
    await tester.tap(find.text('Passphrase'));
    await settle(tester);
    expect(find.text('Number of words'), findsOneWidget);
    expect((await GeneratorSettings.read()).type, GeneratorType.passphrase);

    await tester.tap(find.text('Vault'));
    await settle(tester);
    await tester.tap(silentTooltip('New item'));
    await settle(tester);
    await tester.tap(find.text('Login'));
    await settle(tester);
    await tester.tap(find.byTooltip('Generate a password'));
    await settle(tester);
    expect(find.text('Use this passphrase'), findsOneWidget);
    await tester.tap(find.text('Password').last);
    await settle(tester);
    // Closes the sheet from its barrier, then the untouched form.
    await tester.tapAt(const Offset(195, 20));
    await settle(tester);
    await tester.binding.handlePopRoute();
    await settle(tester);

    await tester.tap(find.text('Generator'));
    await settle(tester);
    expect(find.text('Number of words'), findsNothing);
    expect(find.text('Length'), findsOneWidget);
    await close(tester);
  });

  testWidgets('says why the vaults could not be read, and tries again', (
    tester,
  ) async {
    setScreen(tester, const Size(390, 844));
    var retries = 0;
    await tester.pumpWidget(
      StorageErrorApp(
        error: PlatformException(
          code: 'Exception encountered',
          message: 'Key mismatch after algorithm change',
        ),
        onRetry: () async {
          retries++;
        },
      ),
    );
    await settle(tester);
    expect(find.text('Your vaults could not be read.'), findsOneWidget);
    expect(find.text('Key mismatch after algorithm change'), findsOneWidget);

    await tester.tap(find.text('Try again'));
    await settle(tester);
    expect(retries, 1);
  });

  /// Fails on a control without a name or under 48 by 48, or on text under
  /// 4.5:1, on the screen as it stands.
  Future<void> checkAccessibility(WidgetTester tester) async {
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await expectLater(tester, meetsGuideline(const _ControlSizeGuideline()));
    await expectLater(tester, meetsGuideline(textContrastGuideline));
  }

  /// Each screen in both themes, then with its text twice as large, the most
  /// Android allows: what no longer fits then fails the test.
  const looks = [
    (ThemeMode.light, 1.0),
    (ThemeMode.dark, 1.0),
    (ThemeMode.light, 2.0),
  ];

  /// Starts the app again in [themeMode], on a screen of [size], with its text
  /// scaled by [textScale].
  Future<void> startIn(
    WidgetTester tester,
    ThemeMode themeMode,
    Size size, {
    double textScale = 1,
  }) async {
    await tester.runAsync(() => appearance.setThemeMode(themeMode));
    setScreen(tester, size);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
  }

  testWidgets(
    'keeps each screen accessible on a desktop, in both themes and large text',
    (tester) async {
      await open(tester, items: [github]);
      FilePickerPlatform.instance = FakeFilePicker()
        ..picked = FakeFile(
          'bitwarden_export.json',
          jsonEncode({
            'encrypted': false,
            'folders': [],
            'items': [
              {
                'type': 1,
                'name': 'Freebox',
                'login': {'username': 'freebox', 'password': 'hunter2'},
              },
            ],
          }),
        );
      Future<void> tapAndCheck(Finder finder) async {
        await tester.tap(finder);
        await settle(tester);
        await checkAccessibility(tester);
      }

      /// The Cancel of the route on top.
      Future<void> cancel() async {
        await tester.ensureVisible(find.text('Cancel').last);
        await settle(tester);
        await tester.tap(find.text('Cancel').last);
        await settle(tester);
      }

      for (final (themeMode, textScale) in looks) {
        await startIn(
          tester,
          themeMode,
          const Size(1280, 800),
          textScale: textScale,
        );
        await tapAndCheck(find.text('GitHub'));
        await tapAndCheck(find.text('Edit'));
        await cancel();

        await tester.tap(find.byTooltip('Personal'));
        await settle(tester);
        await tapAndCheck(find.byTooltip('Vault settings'));
        await tester.ensureVisible(settingsButton('Encrypted key', 'Export'));
        await settle(tester);
        await tapAndCheck(settingsButton('Encrypted key', 'Export'));
        await cancel();
        await tester.ensureVisible(find.text('Full sync'));
        await settle(tester);
        await checkAccessibility(tester);
        await tester.ensureVisible(find.text('Relays'));
        await settle(tester);
        await tapAndCheck(find.text('Relays'));
        await tester.ensureVisible(find.text('Add a relay'));
        await settle(tester);
        await tapAndCheck(find.text('Add a relay'));
        await cancel();
        await tester.tap(find.byTooltip('Back'));
        await settle(tester);
        await tester.ensureVisible(find.text('File servers'));
        await settle(tester);
        await tapAndCheck(find.text('File servers'));

        await tapAndCheck(find.byTooltip('Generator'));
        await tapAndCheck(silentTooltip('Settings'));
        await tester.ensureVisible(find.text('Export'));
        await settle(tester);
        await tapAndCheck(find.text('Export'));
        await cancel();
        await write(tester, find.text('Import'));
        await checkAccessibility(tester);
        await cancel();

        await tapAndCheck(find.byTooltip('Add a vault'));
        await tapAndCheck(find.text('Create a vault'));
        await cancel();
        await tester.tap(find.byTooltip('Add a vault'));
        await settle(tester);
        await tester.tap(find.text('Open a vault'));
        await settle(tester);
        await tapAndCheck(find.text('Other ways to open it'));
        await cancel();
      }
      await close(tester);
    },
  );

  testWidgets(
    'keeps each screen accessible on a phone, in both themes and large text',
    (tester) async {
      await open(tester, items: [github]);
      Future<void> tapAndCheck(Finder finder) async {
        await tester.tap(finder);
        await settle(tester);
        await checkAccessibility(tester);
      }

      for (final (themeMode, textScale) in looks) {
        await startIn(
          tester,
          themeMode,
          const Size(390, 844),
          textScale: textScale,
        );
        await checkAccessibility(tester);
        await tapAndCheck(find.byTooltip('Vaults'));
        await tester.tap(find.text('Personal'));
        await settle(tester);
        await tapAndCheck(find.text('GitHub'));
        await tester.pageBack();
        await settle(tester);
        await tapAndCheck(find.text('Generator'));
        await tapAndCheck(find.text('Settings'));
      }
      await close(tester);
    },
  );

  testWidgets(
    'keeps the welcome screen accessible, in both themes and large text',
    (tester) async {
      await open(tester);
      for (final (themeMode, textScale) in looks) {
        await startIn(
          tester,
          themeMode,
          const Size(390, 844),
          textScale: textScale,
        );
        expect(find.text('SUBMARINE'), findsOneWidget);
        await checkAccessibility(tester);
      }
      await close(tester);
    },
  );

  testWidgets('shrinks the welcome sonar before the page scrolls', (
    tester,
  ) async {
    await open(tester);
    double sonar() => tester.getSize(find.byType(Sonar)).height;
    double overflow() => tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position
        .maxScrollExtent;

    await startIn(tester, ThemeMode.light, const Size(800, 1000));
    expect(sonar(), 220);
    expect(overflow(), 0);
    expect(tester.getSize(find.byType(SingleChildScrollView)).width, 800);

    await startIn(tester, ThemeMode.light, const Size(800, 300));
    expect(sonar(), 120);
    expect(overflow(), greaterThan(0));
    await close(tester);
  });

  testWidgets(
    'keeps the lock screen accessible, in both themes and large text',
    (tester) async {
      await open(
        tester,
        items: [github],
        lockSettings: const LockSettings(enabled: true),
      );
      for (final (themeMode, textScale) in looks) {
        await startIn(
          tester,
          themeMode,
          const Size(1280, 800),
          textScale: textScale,
        );
        expect(find.text('Your vaults are locked.'), findsOneWidget);
        await checkAccessibility(tester);
      }

      tester.platformDispatcher.textScaleFactorTestValue = 1;
      await unlockWith(tester, find.text('Unlock'));
      await tester.tap(silentTooltip('Settings'));
      await settle(tester);
      await setLockPassword(tester, 'correct horse battery');
      await tester.tap(find.byTooltip('Lock (Ctrl+L)'));
      await settle(tester);
      await tester.enterText(
        find.widgetWithText(TextField, 'Lock password'),
        'correct horse batter',
      );
      await tapUntil(
        tester,
        find.text('Unlock'),
        () => find.text('This is not the lock password.').evaluate().isNotEmpty,
      );
      expect(find.text('This is not the lock password.'), findsOneWidget);
      for (final (themeMode, textScale) in looks) {
        await tester.runAsync(() => appearance.setThemeMode(themeMode));
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        await settle(tester);
        await checkAccessibility(tester);
      }
      await close(tester);
    },
  );

  testWidgets('tells screen readers what the screen shows, and what changes', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(supportsAnnounce: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    setScreen(tester, const Size(1280, 800));
    watchClipboard(tester);
    await open(tester, items: [github]);
    await tester.pumpWidget(
      SubmarineApp(
        vaults: vaults,
        lock: lock,
        appearance: appearance,
        clipboard: clipboard,
        screenCapture: screenCapture,
        mail: mail,
      ),
    );
    await settle(tester);
    await tester.tap(find.text('GitHub'));
    await settle(tester);

    expect(
      tester.getSemantics(
        find.descendant(
          of: find.byType(ListView),
          matching: find.text('GitHub'),
        ),
      ),
      isSemantics(isButton: true, isSelected: true),
    );
    expect(
      tester.getSemantics(
        find.descendant(
          of: find.byType(FilterColumn),
          matching: find.text('All items'),
        ),
      ),
      isSemantics(isButton: true, isSelected: true),
    );
    expect(find.bySemanticsLabel('Hidden value'), findsOneWidget);

    tester.takeAnnouncements();
    await tester.tap(
      find.descendant(
        of: find.ancestor(
          of: find.text('Password'),
          matching: find.byType(FieldTile),
        ),
        matching: find.byTooltip('Copy'),
      ),
    );
    await settle(tester);
    expect(tester.takeAnnouncements(), [isAccessibilityAnnouncement('Copied')]);

    await tester.tap(find.byTooltip('Generator'));
    await settle(tester);
    final length = tester.widget<Slider>(find.byType(Slider)).value.round();
    expect(find.semantics.byValue('$length characters'), findsOne);
    await close(tester);
  });
}

/// Android's 48 by 48, above iOS's 44, for the controls only: text that can
/// be selected is a line of text, which WCAG 2.5.8 leaves out.
class _ControlSizeGuideline extends MinimumTapTargetGuideline {
  const _ControlSizeGuideline()
    : super(
        size: const Size(48, 48),
        link: 'https://www.w3.org/WAI/WCAG22/Understanding/target-size-minimum',
      );

  @override
  bool shouldSkipNode(SemanticsNode node) {
    final flags = node.flagsCollection;
    return (flags.isTextField && flags.isReadOnly) ||
        super.shouldSkipNode(node);
  }
}

/// Lets the user in every time, and counts how often it was asked to.
class FakeFilePicker extends FilePickerPlatform {
  PlatformFile? picked;
  String? savedName;
  Uint8List? savedBytes;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => picked;

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    savedName = fileName;
    savedBytes = bytes;
    return Uri.file('/tmp/$fileName');
  }
}

final class FakeFile extends PlatformFile {
  FakeFile(this.name, String content) : _bytes = utf8.encode(content);

  @override
  final String name;
  final Uint8List _bytes;

  @override
  Uri get uri => Uri.file('/tmp/$name');

  @override
  Never get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => _bytes.length;

  @override
  Future<int?> length() async => _bytes.length;

  @override
  Future<Uint8List> readAsBytes() async => _bytes;

  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(_bytes);
}

/// A signer app on Android (NIP-55) with a key of its own, reached as
/// ndk_flutter does. It answers at once, unless [hold] keeps its answers back,
/// and refuses when told to.
class FakeSignerApp {
  FakeSignerApp(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, _answer);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  static const _channel = MethodChannel('ndk');

  final signer = const Bip340EventSignerFactory().createWithNewKeyPair();
  var decryptions = 0;
  var refuses = false;
  Completer<void>? hold;

  Future<Map<String, String?>> _answer(MethodCall call) async {
    final arguments = call.arguments as Map;
    final type = arguments['type'];
    if (type == 'nip44_decrypt') decryptions++;
    await hold?.future;
    if (refuses) throw PlatformException(code: 'REJECTED');
    final text = arguments['uri_data'] as String;
    final pubkey = arguments['pubKey'] as String;
    return {
      'signature': switch (type) {
        'nip44_encrypt' => await signer.encryptNip44(
          plaintext: text,
          recipientPubKey: pubkey,
        ),
        'nip44_decrypt' => await signer.decryptNip44(
          ciphertext: text,
          senderPubKey: pubkey,
        ),
        _ => throw UnimplementedError('$type'),
      },
    };
  }
}

class FakeDeviceAuth implements DeviceAuth {
  var available = true;
  var asked = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> authenticate(String reason) async {
    asked++;
    return true;
  }
}

/// Accepts every event and holds none: enough for a vault to sync from it.
/// [rumor] sealed by [sender], gift wrapped to [recipient], as NIP-59 does.
Future<Nip01Event> _giftWrap(
  Nip01Event rumor,
  EventSigner sender,
  String recipient,
) async {
  final seal = await sender.sign(
    Nip01Event(
      pubKey: sender.getPublicKey(),
      kind: GiftWrap.kSealEventKind,
      tags: const [],
      content: (await sender.encryptNip44(
        plaintext: Nip01EventModel.fromEntity(rumor).toJsonString(),
        recipientPubKey: recipient,
      ))!,
    ),
  );
  return GiftWrap.wrapEvent(
    recipientPublicKey: recipient,
    sealEvent: seal,
    eventSignerFactory: const Bip340EventSignerFactory(),
  );
}

class _EmptyRelay {
  _EmptyRelay({this.closing});

  /// Why it ends every request with a CLOSED, if it does.
  String? closing;

  /// The kind of event it refuses, and why, if any.
  ({int kind, String reason})? refusal;

  /// Whether it leaves the events it gets without an answer, as out of reach.
  var silent = false;

  late final HttpServer _server;
  final received = <Map<String, dynamic>>[];

  String get url => 'ws://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.transform(WebSocketTransformer()).listen((socket) {
      socket.listen((data) {
        switch (jsonDecode(data as String)) {
          case ['REQ', final String id, ...]:
            socket.add(
              jsonEncode(switch (closing) {
                final reason? => ['CLOSED', id, reason],
                null => ['EOSE', id],
              }),
            );
          case ['EVENT', final Map<String, dynamic> event] when !silent:
            received.add(event);
            socket.add(
              jsonEncode(switch (refusal) {
                (:final kind, :final reason) when kind == event['kind'] => [
                  'OK',
                  event['id'],
                  false,
                  reason,
                ],
                _ => ['OK', event['id'], true, ''],
              }),
            );
        }
      });
    });
  }

  Future<void> stop() => _server.close(force: true);
}
