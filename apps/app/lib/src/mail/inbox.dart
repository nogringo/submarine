import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ndk/ndk.dart' show Nip19;
import 'package:nostr_passwords/nostr_passwords.dart';
import 'package:url_launcher/url_launcher.dart';

import '../context.dart';
import '../items/field_tile.dart';
import '../theme/theme.dart';
import '../vaults/vaults.dart';
import '../widgets/copy_button.dart';
import '../widgets/row_menu.dart';
import '../widgets/selectable_area.dart';
import '../widgets/spinning_icon.dart';
import '../widgets/spoken_status.dart';

/// The emails and private messages of an item's mailbox, synced while it
/// shows, unless [Vaults.pauseSync] paused the syncing.
class Inbox extends StatefulWidget {
  const Inbox({super.key, required this.mailboxKey, required this.title});

  /// The nsec the item holds.
  final String mailboxKey;

  final String title;

  @override
  State<Inbox> createState() => _InboxState();
}

class _InboxState extends State<Inbox> {
  late final Mailbox _mailbox;
  late final UndoableDeletions _deletions;
  bool? _paused;
  StreamSubscription<void>? _live;
  Future<void>? _syncing;
  var _messages = const <MailMessage>[];
  var _reading = false;
  var _readAgain = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final vaults = Vaults.of(context);
    if (_paused == null) {
      _mailbox = Mailbox(
        ndk: vaults.ndk,
        signer: vaults.ndk.config.eventSignerFactory.create(
          privateKey: Nip19.decode(widget.mailboxKey),
        ),
        indexers: vaults.indexers,
      );
      _deletions = UndoableDeletions(
        _mailbox,
        onSettled: () {
          if (mounted) unawaited(_read());
        },
      );
      unawaited(_read());
    }
    if (vaults.syncPaused == _paused) return;
    _paused = vaults.syncPaused;
    if (vaults.syncPaused) {
      _pause();
      // The system may stop the app before their time.
      unawaited(_deletions.flush());
    } else {
      _sync();
    }
  }

  @override
  void dispose() {
    _pause();
    // A fetch under way may still sign its AUTH.
    unawaited(
      Future.wait([_deletions.flush(), ?_syncing])
          .whenComplete(_mailbox.signer.dispose),
    );
    super.dispose();
  }

  void _sync() {
    _syncing ??= _fetch().whenComplete(() {
      if (mounted) setState(() => _syncing = null);
    });
  }

  /// Subscribes before fetching the latest messages, for none to arrive in
  /// between.
  Future<void> _fetch() async {
    try {
      await _mailbox.fetchRelays();
      if (!mounted || _paused!) return;
      _live ??= _mailbox.subscribe().listen((_) => unawaited(_read()));
      await _mailbox.fetch();
    } catch (error, stack) {
      _report(error, stack, 'while fetching the inbox');
    }
    if (mounted) await _read();
  }

  void _pause() {
    unawaited(_live?.cancel());
    _live = null;
  }

  /// Folds the reads asked for while one runs into a single next one.
  Future<void> _read() async {
    if (_reading) {
      _readAgain = true;
      return;
    }
    _reading = true;
    try {
      do {
        _readAgain = false;
        final messages = await _mailbox.messages();
        if (!mounted) return;
        setState(() => _messages = messages);
      } while (_readAgain);
    } catch (error, stack) {
      _report(error, stack, 'while reading the inbox');
    } finally {
      _reading = false;
    }
  }

  void _delete(MailMessage message) {
    _deletions.delete(message);
    if (mounted) setState(() {});
  }

  void _undo(MailMessage message) =>
      setState(() => _deletions.undo(message.wrapId));

  void _report(Object error, StackTrace stack, String context) =>
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'submarine',
          context: ErrorDescription(context),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final syncing = _syncing != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  widget.title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: palette.muted,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: l10n.refreshInbox,
              onPressed: syncing ? null : () => setState(_sync),
              icon: SpinningIcon(
                Icons.refresh_rounded,
                spinning: syncing,
                size: 20,
                color: palette.muted,
              ),
            ),
          ],
        ),
        FieldCard(
          children: [
            if (_messages.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  syncing ? l10n.inboxFetching : l10n.inboxEmpty,
                  style: TextStyle(color: palette.muted),
                ),
              ),
            for (final message in _messages)
              if (_deletions.contains(message.wrapId))
                _DeletedRow(
                  key: ValueKey(message.wrapId),
                  onUndo: () => _undo(message),
                )
              else
                _MessageRow(
                  key: ValueKey(message.wrapId),
                  message: message,
                  onTap: () => _showMessage(
                    context,
                    _mailbox,
                    message,
                    onDelete: () => _delete(message),
                  ),
                  onDelete: () => _delete(message),
                ),
          ],
        ),
      ],
    );
  }
}

/// Deleted from its row: with the button that takes the place of its date
/// under the pointer or the focus, with a swipe of a finger, or from its menu.
class _MessageRow extends StatefulWidget {
  const _MessageRow({
    super.key,
    required this.message,
    required this.onTap,
    required this.onDelete,
  });

  final MailMessage message;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_MessageRow> createState() => _MessageRowState();
}

class _MessageRowState extends State<_MessageRow> {
  var _hovered = false;
  var _focused = false;

  Future<void> _openMenu([Offset? pointer]) async {
    final delete = await showRowMenu<bool>(
      context,
      pointer: pointer,
      items: [
        PopupMenuItem(
          value: true,
          child: Row(
            children: [
              const Icon(Icons.delete_outline_rounded, size: 20),
              const SizedBox(width: 12),
              Text(context.l10n.delete),
            ],
          ),
        ),
      ],
    );
    if (mounted && (delete ?? false)) widget.onDelete();
  }

  Widget _swiped(BuildContext context, Widget child) {
    final colors = Theme.of(context).colorScheme;
    return Dismissible(
      key: ValueKey(widget.message.wrapId),
      // Under a mouse, a click that moves by a pixel would start a swipe.
      direction: _hovered ? DismissDirection.none : DismissDirection.endToStart,
      // Its place goes to the button that undoes it.
      resizeDuration: null,
      background: Container(
        color: colors.error,
        alignment: AlignmentDirectional.centerEnd,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Icon(Icons.delete_outline_rounded, color: colors.onError),
      ),
      onDismissed: (_) => widget.onDelete(),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final message = widget.message;
    final showsDelete = _hovered || _focused;
    const name = TextStyle(fontSize: 15, fontWeight: FontWeight.w600);
    final (icon, kind, sender, senderStyle, summary) = switch (message) {
      Email(:final from, :final fromName, :final subject) => (
        Icons.mail_outline_rounded,
        l10n.email,
        fromName ?? from,
        name,
        subject.isEmpty ? l10n.noSubject : subject,
      ),
      DirectMessage(:final pubkey, :final text) => (
        Icons.chat_bubble_outline_rounded,
        l10n.privateMessage,
        _shortNpub(pubkey),
        monoStyle.copyWith(fontSize: 14),
        text.trim().split('\n').first,
      ),
    };
    final date = _formatDate(context, message.date);
    return Semantics(
      button: true,
      label: '$kind, $sender, $summary, $date',
      onTap: widget.onTap,
      customSemanticsActions: {
        CustomSemanticsAction(label: l10n.delete): widget.onDelete,
      },
      excludeSemantics: true,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: _openMenu,
        onSecondaryTapUp: (details) => _openMenu(details.globalPosition),
        onHover: (hovered) => setState(() => _hovered = hovered),
        onFocusChange: (focused) => setState(() => _focused = focused),
        // Inside the InkWell, which loses its highlight when moved in the tree.
        child: _swiped(
          context,
          Padding(
            padding: EdgeInsets.fromLTRB(16, 12, showsDelete ? 8 : 16, 12),
            child: ConstrainedBox(
              // As high as its delete button, shown or not.
              constraints: const BoxConstraints(minHeight: 40),
              child: Row(
                children: [
                  Icon(icon, color: palette.muted),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                sender,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: senderStyle,
                              ),
                            ),
                            if (!showsDelete) ...[
                              const SizedBox(width: 8),
                              Text(
                                date,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: palette.muted,
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          summary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13, color: palette.muted),
                        ),
                      ],
                    ),
                  ),
                  if (showsDelete)
                    SizedBox.square(
                      dimension: 40,
                      child: IconButton(
                        tooltip: l10n.delete,
                        onPressed: widget.onDelete,
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.delete_outline_rounded),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// In the place of a message deleted, while it can be undone.
class _DeletedRow extends StatelessWidget {
  const _DeletedRow({super.key, required this.onUndo});

  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SpokenStatus(
      message: l10n.messageDeleted,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: ConstrainedBox(
          // As high as the message it replaces.
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.messageDeleted,
                  style: TextStyle(color: context.palette.muted),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(onPressed: onUndo, child: Text(l10n.undo)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Its start and its end, which tell two keys apart, as a whole npub fills
/// the line.
String _shortNpub(String pubkey) {
  final npub = Nip19.encodePubKey(pubkey);
  return '${npub.substring(0, 12)}...${npub.substring(npub.length - 6)}';
}

/// The time for today's messages, the date for older ones, its year only when
/// it is another one.
String _formatDate(BuildContext context, DateTime date) {
  final locale = Localizations.localeOf(context).toLanguageTag();
  final local = date.toLocal();
  final now = DateTime.now();
  final format = DateUtils.isSameDay(local, now)
      ? DateFormat.Hm(locale)
      : local.year == now.year
      ? DateFormat.MMMd(locale)
      : DateFormat.yMMMd(locale);
  return format.format(local);
}

/// In a dialog on wide screens, in a sheet on phones, as the generator.
Future<void> _showMessage(
  BuildContext context,
  Mailbox mailbox,
  MailMessage message, {
  required VoidCallback onDelete,
}) {
  final wide = context.isWide;
  final view = _MessageView(
    mailbox: mailbox,
    message: message,
    closable: wide,
    onDelete: onDelete,
  );
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: view,
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: view,
      ),
    ),
  );
}

class _MessageView extends StatefulWidget {
  const _MessageView({
    required this.mailbox,
    required this.message,
    required this.closable,
    required this.onDelete,
  });

  final Mailbox mailbox;
  final MailMessage message;

  /// Shows a close button, where no drag handle closes the view.
  final bool closable;

  final VoidCallback onDelete;

  @override
  State<_MessageView> createState() => _MessageViewState();
}

class _MessageViewState extends State<_MessageView> {
  /// The message, a large email downloaded once the view opens.
  late Future<MailMessage> _opened = _open();

  var _saveFailed = false;

  Future<MailMessage> _open() async => switch (widget.message) {
    final Email email when email.text == null => widget.mailbox.download(email),
    final message => message,
  };

  Future<void> _save(Email email) async {
    setState(() => _saveFailed = false);
    try {
      await FilePicker.saveFile(
        fileName: _emlFileName(email.subject),
        bytes: utf8.encode(email.mime!),
        mimeType: 'message/rfc822',
      );
    } catch (_) {
      if (mounted) setState(() => _saveFailed = true);
    }
  }

  void _delete() {
    Navigator.pop(context);
    widget.onDelete();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final message = widget.message;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final (title, sender) = switch (message) {
      Email(:final from, :final fromName, :final subject) => (
        subject.isEmpty ? l10n.noSubject : subject,
        fromName == null ? from : '$fromName <$from>',
      ),
      DirectMessage(:final pubkey) => (
        l10n.privateMessage,
        Nip19.encodePubKey(pubkey),
      ),
    };
    return SelectableArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).dialogTheme.titleTextStyle,
                ),
              ),
              // Lines the icons up with the text, past their padding.
              Transform.translate(
                offset: const Offset(8, -8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // TODO: say when the email has attachments
                    if (message is Email)
                      FutureBuilder(
                        future: _opened,
                        builder: (context, snapshot) => IconButton(
                          tooltip: l10n.saveEmail,
                          onPressed: switch (snapshot.data) {
                            final Email email => () => unawaited(_save(email)),
                            _ => null,
                          },
                          icon: const Icon(Icons.download_rounded),
                        ),
                      ),
                    IconButton(
                      tooltip: l10n.delete,
                      onPressed: _delete,
                      icon: const Icon(Icons.delete_outline_rounded),
                    ),
                    if (widget.closable)
                      IconButton(
                        tooltip: l10n.close,
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close_rounded),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(sender, style: TextStyle(color: palette.muted)),
          Text(
            DateFormat.yMMMd(locale).add_Hm().format(message.date.toLocal()),
            style: TextStyle(fontSize: 13, color: palette.muted),
          ),
          if (_saveFailed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                l10n.exportFailed,
                style: TextStyle(color: palette.danger),
              ),
            ),
          const Divider(height: 32),
          FutureBuilder(
            future: _opened,
            builder: (context, snapshot) => switch (snapshot) {
              AsyncSnapshot(:final data?) => _LinkedText(switch (data) {
                Email(:final text) => text!,
                DirectMessage(:final text) => text,
              }),
              AsyncSnapshot(hasError: true) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.emailDownloadFailed,
                    style: TextStyle(color: palette.danger),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _opened = _open()),
                    child: Text(l10n.tryAgain),
                  ),
                ],
              ),
              _ => const Center(child: CircularProgressIndicator()),
            },
          ),
        ],
      ),
    );
  }
}

/// [subject] as a file name, without the characters file systems refuse.
String _emlFileName(String subject) {
  final name = subject
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim()
      .characters
      .take(80)
      .toString();
  return '${name.isEmpty ? 'email' : name}.eml';
}

/// [text] with its web links tappable, each opened once the user saw where it
/// leads, as anyone can send an email.
class _LinkedText extends StatefulWidget {
  const _LinkedText(this.text);

  final String text;

  @override
  State<_LinkedText> createState() => _LinkedTextState();
}

class _LinkedTextState extends State<_LinkedText> {
  final _recognizers = <TapGestureRecognizer>[];

  /// Its last character is not the punctuation of the sentence around it.
  static final _link = RegExp(r'''https?://[^\s<>"]*[^\s<>"'.,;:!?()\[\]]''');

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final color = context.palette.signal;
    final style = TextStyle(
      color: color,
      decoration: TextDecoration.underline,
      decorationColor: color,
    );
    final text = widget.text;
    final spans = <InlineSpan>[];
    var start = 0;
    for (final match in _link.allMatches(text)) {
      final uri = Uri.tryParse(match[0]!);
      if (uri == null || uri.host.isEmpty) continue;
      final recognizer = TapGestureRecognizer()
        ..onTap = () => unawaited(_open(uri));
      _recognizers.add(recognizer);
      spans
        ..add(TextSpan(text: text.substring(start, match.start)))
        ..add(TextSpan(text: match[0], style: style, recognizer: recognizer));
      start = match.end;
    }
    spans.add(TextSpan(text: text.substring(start)));
    return Text.rich(TextSpan(children: spans));
  }

  Future<void> _open(Uri uri) async {
    final l10n = context.l10n;
    final palette = context.palette;
    final open = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.openLinkTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              uri.host,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$uri',
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: palette.muted),
                  ),
                ),
                // A link from an email may sign in, as a reset link does.
                CopyButton(
                  value: '$uri',
                  sensitive: true,
                  tooltip: l10n.copyLink,
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.openLink),
          ),
        ],
      ),
    );
    if (open ?? false) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}
