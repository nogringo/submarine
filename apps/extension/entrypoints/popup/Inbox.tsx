import chatBubble from "@material-design-icons/svg/round/chat_bubble_outline.svg";
import deleteOutline from "@material-design-icons/svg/round/delete_outline.svg";
import mailOutline from "@material-design-icons/svg/round/mail_outline.svg";
import { npubEncode } from "nostr-tools/nip19";
import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { Button } from "react-aria-components";
import { type IntlShape, useIntl } from "react-intl";
import { IconButton, TextButton } from "@/components/Button";
import { Icon } from "@/components/Icon";
import { ContextMenu, menuPoint } from "@/components/MoreMenu";
import { SyncArrows } from "@/components/SyncButton";
import { callCore, type MailMessage } from "@/lib/core";
import { dayFormat, timeFormat } from "@/lib/i18n";
import { MessageSheet } from "./MessageSheet";
import "./Inbox.css";

/**
 * The emails and private messages of the mailbox of an item, its key an nsec, synced while it shows,
 * as in the app. Read again each time `revision` goes up. A message opens in a sheet. Once deleted,
 * its row offers to undo it for a while.
 */
export function Inbox({
  mailboxKey,
  title,
  revision,
}: {
  mailboxKey: string;
  title: string;
  revision: number;
}) {
  const intl = useIntl();
  const { formatMessage: t } = intl;
  const [messages, setMessages] = useState<MailMessage[]>([]);
  const [syncing, setSyncing] = useState(true);
  const [opened, setOpened] = useState<MailMessage>();
  const sync = () => {
    setSyncing(true);
    void callCore("syncInbox", { key: mailboxKey }).finally(() => setSyncing(false));
  };
  // biome-ignore lint/correctness/useExhaustiveDependencies: synced once per mailbox shown.
  useEffect(() => {
    sync();
    return () => void callCore("closeInbox", { key: mailboxKey });
  }, [mailboxKey]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: revision tells when to read again.
  useEffect(() => {
    let current = true;
    void callCore("inbox", { key: mailboxKey }).then((messages) => {
      if (current) setMessages(messages);
    });
    return () => {
      current = false;
    };
  }, [mailboxKey, revision]);
  const change = (method: "deleteMessage" | "undoDeleteMessage", { wrapId }: MailMessage) => {
    const deleted = method === "deleteMessage";
    // Shown before the core tells.
    setMessages((messages) =>
      messages.map((message) => (message.wrapId === wrapId ? { ...message, deleted } : message)),
    );
    void callCore(method, { key: mailboxKey, wrapId });
  };
  return (
    <section className="inbox">
      <div className="inbox-header">
        <h2 className="item-detail-section-title">{title}</h2>
        <Button
          className="button icon-button"
          aria-label={t({ id: "refreshInbox" })}
          isPending={syncing}
          onPress={sync}
        >
          <SyncArrows turning={syncing} size={20} refresh />
        </Button>
      </div>
      <div className="field-card">
        {messages.length === 0 ? (
          <p className="inbox-empty">{t({ id: syncing ? "inboxFetching" : "inboxEmpty" })}</p>
        ) : (
          <ul className="inbox-messages">
            {messages.map((message) => (
              <MessageRow
                key={message.wrapId}
                message={message}
                intl={intl}
                onOpen={() => setOpened(message)}
                onDelete={() => change("deleteMessage", message)}
                onUndo={() => change("undoDeleteMessage", message)}
              />
            ))}
          </ul>
        )}
      </div>
      {opened && (
        <MessageSheet
          mailboxKey={mailboxKey}
          message={opened}
          onClose={() => setOpened(undefined)}
          onDelete={() => {
            setOpened(undefined);
            change("deleteMessage", opened);
          }}
        />
      )}
    </section>
  );
}

/**
 * Deleted with the button that takes the place of its date under the pointer or the focus, or from
 * its menu.
 */
function MessageRow({
  message,
  intl,
  onOpen,
  onDelete,
  onUndo,
}: {
  message: MailMessage;
  intl: IntlShape;
  onOpen: () => void;
  onDelete: () => void;
  onUndo: () => void;
}) {
  const { formatMessage: t } = intl;
  const row = useRef<HTMLLIElement>(null);
  const wasDeleted = useRef(false);
  const deletedId = useId();
  const [menu, setMenu] = useState<{ x: number; y: number }>();
  useLayoutEffect(() => {
    const item = row.current;
    return () => {
      // The focus would leave the list with the row.
      if (!item?.contains(document.activeElement)) return;
      const next = item.nextElementSibling ?? item.previousElementSibling;
      next?.querySelector("button")?.focus();
    };
  }, []);
  if (message.deleted) {
    wasDeleted.current = true;
    return (
      <li ref={row} className="inbox-item inbox-deleted">
        <span id={deletedId}>{t({ id: "messageDeleted" })}</span>
        <TextButton autoFocus aria-describedby={deletedId} onPress={onUndo}>
          {t({ id: "undo" })}
        </TextButton>
      </li>
    );
  }
  const [icon, kind, sender, summary] =
    message.kind === "email"
      ? [mailOutline, t({ id: "email" }), message.fromName ?? message.from, message.subject]
      : [
          chatBubble,
          t({ id: "privateMessage" }),
          shortNpub(message.pubkey),
          message.text.trim().split("\n")[0] ?? "",
        ];
  return (
    <li
      ref={row}
      className="inbox-item"
      onContextMenu={(event) => {
        event.preventDefault();
        setMenu(menuPoint(event));
      }}
    >
      <Button className="inbox-message" autoFocus={wasDeleted.current} onPress={onOpen}>
        <span role="img" aria-label={kind} title={kind}>
          <Icon src={icon} />
        </span>
        <span className="inbox-message-text">
          <span className="inbox-message-top">
            <span className={message.kind === "email" ? "inbox-sender" : "inbox-sender mono"}>
              {sender}
            </span>
            <span className="inbox-date">{formatDate(message.date, intl)}</span>
          </span>
          <span className="inbox-summary">
            {message.kind === "email" && !summary ? t({ id: "noSubject" }) : summary}
          </span>
        </span>
      </Button>
      <IconButton
        className="inbox-delete"
        icon={deleteOutline}
        label={t({ id: "delete" })}
        onPress={onDelete}
      />
      {menu && (
        <ContextMenu
          x={menu.x}
          y={menu.y}
          label={sender}
          actions={[{ id: "delete", label: t({ id: "delete" }), icon: deleteOutline }]}
          onAction={onDelete}
          onClose={() => setMenu(undefined)}
        />
      )}
    </li>
  );
}

/** Its start and its end, which tell two keys apart, as a whole npub fills the line. */
function shortNpub(pubkey: string) {
  const npub = npubEncode(pubkey);
  return `${npub.slice(0, 12)}...${npub.slice(-6)}`;
}

/** The time for today's messages, the date for older ones, its year only when it is another one. */
function formatDate(date: number, intl: IntlShape) {
  const day = new Date(date);
  const now = new Date();
  if (day.toDateString() === now.toDateString()) return intl.formatTime(date, timeFormat);
  const thisYear = day.getFullYear() === now.getFullYear();
  return intl.formatDate(date, thisYear ? { ...dayFormat, year: undefined } : dayFormat);
}
