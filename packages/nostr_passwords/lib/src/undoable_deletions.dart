import 'dart:async';

import 'mailbox.dart';

/// Deletes messages of [mailbox] once [delay] passed, for the user to [undo]
/// it until then: the relays asked to delete a message do not give it back.
class UndoableDeletions {
  UndoableDeletions(
    this.mailbox, {
    this.delay = const Duration(seconds: 5),
    required this.onSettled,
  });

  final Mailbox mailbox;
  final Duration delay;

  /// Tells that a deletion went through, for [Mailbox.messages] to be read
  /// again, or failed, its message then no longer deleted.
  final void Function() onSettled;

  final _waiting = <String, (MailMessage, Timer)>{};
  final _sent = <String>{};

  /// Whether the message of the gift wrap [wrapId] was deleted, and not undone.
  bool contains(String wrapId) =>
      _waiting.containsKey(wrapId) || _sent.contains(wrapId);

  void delete(MailMessage message) {
    if (contains(message.wrapId)) return;
    _waiting[message.wrapId] = (
      message,
      Timer(delay, () => unawaited(_send(message))),
    );
  }

  /// Does nothing once the relays were asked to delete it.
  void undo(String wrapId) => _waiting.remove(wrapId)?.$2.cancel();

  /// Deletes the messages waiting without [delay]. To call when the user
  /// leaves the mailbox: they can no longer undo.
  Future<void> flush() => Future.wait([
    for (final (message, _) in [..._waiting.values]) _send(message),
  ]);

  Future<void> _send(MailMessage message) async {
    _waiting.remove(message.wrapId)?.$2.cancel();
    _sent.add(message.wrapId);
    try {
      await mailbox.delete(message);
    } catch (_) {
      _sent.remove(message.wrapId);
      rethrow;
    } finally {
      onSettled();
    }
  }
}
