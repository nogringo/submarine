import type { Cipher } from "./cipher";
import type { GeneratorSettings } from "./generator";

export interface CoreRequest {
  method: string;
  args?: unknown;
}

export type CoreReply = { result: unknown } | { error: { code: string; message: string | null } };

/** An error of the core, which the user can be told about by its code. */
export class CoreError extends Error {
  constructor(
    readonly code: string,
    message: string | null,
  ) {
    super(message ?? code);
    this.name = "CoreError";
  }
}

/** A vault opened on this device, as the popup sees it: without its key. */
export interface Vault {
  pubkey: string;
  name: string;
  /** In ARGB, as the app saves it. */
  color: number;
}

/** An item as a list shows it. */
export interface ItemSummary {
  /** The pubkey of its vault. */
  vault: string;
  id: string;
  /** Bitwarden's cipher type: 1 for a login, 2 a secure note, and so on. */
  type: number;
  name: string;
  /** A login's username, a card's brand and last digits, and so on. */
  subtitle: string | null;
  /** What the copy button of its row copies, as in the app. */
  copies: "password" | "number" | null;
}

/** An item in full. */
export interface Item {
  /** The pubkey of its vault. */
  vault: string;
  id: string;
  cipher: Cipher;
  /** The versions it was read from, which a change saved with `updateItem` builds on. */
  base: unknown[];
  /** The mailboxes it holds: an nsec in a hidden field, and its address, its npub at a bridge. */
  mailboxes: Mailbox[];
}

export interface Mailbox {
  /** The nsec, by which the core's inbox methods name the mailbox. */
  key: string;
  address: string;
}

/** The lists a new email address publishes, as the app's email settings name them. */
export type MailListName = "address" | "inbox" | "servers";

/** The email settings of this device, for the new email addresses. */
export type MailSettings = {
  bridge: string;
  defaultBridge: string;
} & Record<MailListName, { urls: string[]; defaults: string[] }>;

/**
 * A message of a mailbox, the newest first in its inbox: an email (nostr-mail) or a private
 * message (NIP-17). An inbox leaves out an email's text and MIME, which `inboxMessage` gives.
 */
export type MailMessage = {
  /** The gift wrap it came in, by which the core names it. */
  wrapId: string;
  /** Who sealed it: the sender of a private message, the bridge of an email. */
  pubkey: string;
  /** In milliseconds. */
  date: number;
  /** Deleted, which `undoDeleteMessage` can still undo. */
  deleted?: boolean;
} & (
  | {
      kind: "email";
      from: string;
      fromName: string | null;
      subject: string;
      /** Plain text, an HTML email's included. */
      text?: string;
      /** The whole message, as a `.eml` file holds it. */
      mime?: string;
    }
  | { kind: "privateMessage"; text: string }
);

/**
 * The lists of the app's filters: every item but the trash, the favorites, the items of one of
 * Bitwarden's cipher types, or the trash. Only the trash lists the items in it.
 */
export type ItemFilter = "all" | "favorites" | "trash" | number;

/** The made-up values a login's custom field can hold, as in the app. */
export type MadeUpValue = "firstName" | "lastName" | "birthDate" | "phoneNumber";

/** Where the sync of a vault stands. */
export interface SyncState {
  pubkey: string;
  /** Failed once every relay did. */
  phase: "idle" | "syncing" | "synced" | "failed";
  /** In ISO 8601, null until the vault reached a relay once. */
  lastSync: string | null;
  /** Changes saved on this device that no relay accepted yet. */
  unsent: number;
  /** Whether a full sync runs. */
  reconciling: boolean;
  /** The relays the last full sync left out, with why, null until one ended. */
  leftOut: Record<string, string> | null;
}

/** The lists of a vault that its settings open, each on a page of its own. */
export type VaultListName = "relays" | "servers";

/** A relay or a Blossom server of a vault, whose private ones only the vault reads. */
export interface VaultAddress {
  url: string;
  private: boolean;
}

export interface VaultLists {
  /** The public ones first. */
  relays: (VaultAddress & { connected: boolean })[];
  /** The public ones first, each in order of preference. */
  servers: VaultAddress[];
  /**
   * Whether saving a list cannot replace a newer one: the newest relay list was looked for, and the
   * vault reached a relay once.
   */
  editable: boolean;
}

/** The port a popup holds open for the vaults to sync, where the core tells what changed. */
export const syncPort = "sync";

/**
 * What the core tells the popups through {@link syncPort}: the sync or the items of a vault moved,
 * or the vaults locked or unlocked, or the messages of a mailbox synced changed.
 */
export type CoreEvent = "vaultsChanged" | "inboxChanged";

/** Whether a lock password protects the vaults, and whether it must unlock them now. */
export interface LockState {
  hasPassword: boolean;
  locked: boolean;
}

/** When the vaults lock themselves once a lock password protects them, as the app offers it. */
export const lockTimeouts = [
  "immediately",
  "oneMinute",
  "fiveMinutes",
  "fifteenMinutes",
  "thirtyMinutes",
  "oneHour",
  "fourHours",
  "onRestart",
] as const;

export type LockTimeout = (typeof lockTimeouts)[number];

/** The core's methods: their arguments and their result. */
export interface CoreMethods {
  lockState: { args: Record<string, never>; result: LockState };
  /** Of 12 characters at least. Leaves the vaults unlocked. */
  setLockPassword: { args: { password: string }; result: null };
  /** Fails with `wrongLockPassword`. */
  changeLockPassword: { args: { current: string; password: string }; result: null };
  /** Fails with `wrongLockPassword`. */
  removeLockPassword: { args: { current: string }; result: null };
  /** Removes every vault from this device, for a forgotten lock password, and the password. */
  forgetVaults: { args: Record<string, never>; result: null };
  /** Stops the sync, and lets go of the vaults' keys and items until unlocked. */
  lock: { args: Record<string, never>; result: null };
  /** Fails with `wrongLockPassword`. */
  unlock: { args: { password: string }; result: null };
  generatePassphrase: { args: Record<string, never>; result: string };
  /**
   * A value generated with the generator's `settings` as the app saves them, a username with
   * `username`, and those settings as applied: the defaults in place of what they lack, the
   * password's length raised to fit its minimums.
   */
  generate: {
    args: { settings: object; username?: boolean };
    result: { value: string; settings: GeneratorSettings };
  };
  /** A made-up value for a login's custom field, as the app offers them. */
  generateValue: { args: { kind: MadeUpValue }; result: string };
  /** A new Nostr key, for a site that asks for an nsec. */
  generateNostrKey: { args: Record<string, never>; result: { nsec: string; npub: string } };
  /** A use of the popup, which pushes the lock back. */
  used: { args: Record<string, never>; result: null };
  lockTimeout: { args: Record<string, never>; result: LockTimeout };
  setLockTimeout: { args: { timeout: LockTimeout }; result: null };
  vaults: { args: Record<string, never>; result: Vault[] };
  /** Opens the vault of an nsec, a key in hex or an ncryptsec that the password decrypts. */
  addVault: {
    args: { key: string; password?: string; name: string; color: number };
    result: Vault;
  };
  /** Creates an empty vault with a new key. */
  createVault: { args: { name: string; color: number }; result: Vault };
  /** Renames a vault or changes its color, on this device. */
  editVault: { args: { vault: string; name?: string; color?: number }; result: Vault };
  /** The key of a vault, as an nsec, asked for only when shown or copied. */
  vaultKey: { args: { vault: string }; result: string };
  /**
   * The key of a vault encrypted with a password of 12 characters at least, as an ncryptsec (NIP-49).
   * Fails with `vaultKeyPasswordTooShort`.
   */
  encryptVaultKey: { args: { vault: string; password: string }; result: string };
  /** Removes a vault from this device, its cache included, while its relays keep it. */
  removeVault: { args: { vault: string }; result: null };
  /**
   * Sends the changes of one vault, or of all without one, and syncs it at once rather than at the
   * next pass.
   */
  syncNow: { args: { vault?: string }; result: null };
  /** Of the vaults syncing, while a popup holds {@link syncPort} open. */
  syncStates: { args: Record<string, never>; result: SyncState[] };
  /**
   * Reads the whole vault on each relay, then gives every relay what it lacks. Its {@link SyncState}
   * tells the relays it left out.
   */
  reconcileVault: { args: { vault: string }; result: null };
  vaultLists: { args: { vault: string }; result: VaultLists };
  /** Publishes the relay list of a vault. The relays it adds get a copy of the vault. */
  setRelays: { args: { vault: string; public: string[]; private: string[] }; result: null };
  /** Publishes the server list of a vault, each list in order of preference. */
  setServers: { args: { vault: string; public: string[]; private: string[] }; result: null };
  /** An address as typed, normalized as the app does, or null if it is not one of `list`. */
  parseAddress: { args: { list: VaultListName; text: string }; result: string | null };
  /**
   * Of one vault, or of all without one, those `filter` keeps, every item but the trash by default,
   * by name, as the app's search finds them. Only the logins for the page at `url` with one, as
   * Bitwarden matches them.
   */
  items: {
    args: { vault?: string; query?: string; url?: string; filter?: ItemFilter };
    result: ItemSummary[];
  };
  /** The types of the items of one vault, or of all without one, trash left out. */
  itemTypes: { args: { vault?: string }; result: number[] };
  /** In the trash or not. Null once gone. */
  item: { args: { vault: string; id: string }; result: Item | null };
  /** Saves a cipher as a new item of the vault. */
  createItem: { args: { vault: string; cipher: Cipher }; result: { id: string } };
  /** Saves ciphers as new items of the vault, in order: an import, a part of it at a time. */
  importItems: { args: { vault: string; ciphers: Cipher[] }; result: null };
  /**
   * The items of a Bitwarden JSON export, as the app imports them, once `password` opens it if it
   * is password protected. Fails with `passwordProtectedExport`, `wrongExportPassword`,
   * `encryptedExport` for one only its Bitwarden account opens, or `notBitwardenExport`.
   */
  openExport: { args: { source: string; password?: string }; result: Cipher[] };
  /**
   * The vault as a Bitwarden JSON export, the trash left out, protected by `password` as Bitwarden
   * protects its exports when given.
   */
  exportVault: { args: { vault: string; password?: string }; result: string };
  /**
   * Saves a cipher as the next version of the `base` the item was read from. Saving over a change
   * synced since keeps both, as a conflict, rather than losing it.
   */
  updateItem: { args: { vault: string; base: unknown[]; cipher: Cipher }; result: null };
  /** Adds an item to the favorites, or takes it out. */
  setFavorite: { args: { vault: string; id: string; favorite: boolean }; result: null };
  /** Moves an item to the trash, where it stays until restored or deleted. */
  trashItem: { args: { vault: string; id: string }; result: null };
  restoreItem: { args: { vault: string; id: string }; result: null };
  /** Deletes an item for good, on every device: asks its relays to delete it too. */
  deleteItem: { args: { vault: string; id: string }; result: null };
  /** The code of a verification key at `at`, in milliseconds, and how long a code lasts, in seconds. */
  totp: { args: { key: string; at: number }; result: { code: string; period: number } };
  mailSettings: { args: Record<string, never>; result: MailSettings };
  /** The bridge of the new email addresses, as typed. Fails with `invalidBridge`. */
  setMailBridge: { args: { text: string }; result: null };
  setMailList: { args: { list: MailListName; urls: string[] }; result: null };
  /** A new mailbox at the bridge of the settings. Saving the item publishes its lists. */
  generateMailbox: { args: Record<string, never>; result: Mailbox };
  /** The messages of a mailbox on this device, the newest first. Fails with `invalidMailboxKey`. */
  inbox: { args: { key: string }; result: MailMessage[] };
  /**
   * Fetches the latest messages of a mailbox, then brings what arrives, telling `inboxChanged`,
   * until `closeInbox` or the popup closes.
   */
  syncInbox: { args: { key: string }; result: null };
  closeInbox: { args: { key: string }; result: null };
  /**
   * A message in full, an email downloaded from Blossom when too large for a gift wrap. Fails with
   * `messageNotFound` or `emailDownloadFailed`.
   */
  inboxMessage: { args: { key: string; wrapId: string }; result: MailMessage };
  /**
   * Deletes a message, on the relays of its mailbox too, once 5 seconds passed to undo it, or the
   * inbox or the popup closed.
   */
  deleteMessage: { args: { key: string; wrapId: string }; result: null };
  undoDeleteMessage: { args: { key: string; wrapId: string }; result: null };
}

/** Calls a method of the Dart core, which runs in the background. */
export async function callCore<M extends keyof CoreMethods>(
  method: M,
  args: CoreMethods[M]["args"],
): Promise<CoreMethods[M]["result"]> {
  const request: CoreRequest = { method, args };
  return resultOf<M>(await browser.runtime.sendMessage(request));
}

/** The result of a reply of the core, or its error thrown. */
export function resultOf<M extends keyof CoreMethods>(reply: string): CoreMethods[M]["result"] {
  const parsed: CoreReply = JSON.parse(reply);
  if ("error" in parsed) throw new CoreError(parsed.error.code, parsed.error.message);
  return parsed.result as CoreMethods[M]["result"];
}
