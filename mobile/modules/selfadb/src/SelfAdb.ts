import { NativeModule, requireNativeModule } from 'expo';

import type {
  AppUpdateCheck,
  AppUpdateState,
  ClipEvent,
  ExitReason,
  FileTransferEntry,
  InstalledApp,
  NotifAppFilter,
  NotifFilterMode,
  PartialFile,
  PermissionRequestResult,
  QuicSelfTestMode,
  QuicStatus,
  RelayEvent,
  SelfAdbModuleEvents,
  StatEvent,
} from './SelfAdb.types';

/** Boot state returned by autoStart(): drives the JS gate. */
export type AutoStartState = 'ready' | 'need-pair' | 'need-connect';

declare class SelfAdbModule extends NativeModule<SelfAdbModuleEvents> {
  /** spake2 pair with the device's own adbd (Android 11+ wireless debugging). */
  pair(host: string, port: number, code: string): Promise<string>;
  /** TLS connect using the stored key. Find host/port via Wireless Debugging settings (or mDNS later). */
  connect(host: string, port: number): Promise<string>;
  /** push the bundled clipboard-agent.dex, launch it via app_process, then open the localhost clip socket. */
  deployAndRun(clipPort: number): Promise<string>;
  /**
   * Drive the whole boot in one call (no manual host/port). Probes the daemon;
   * if dead and paired, self-enables wireless debugging + mDNS-connects + deploys.
   * Returns "ready" | "need-pair" | "need-connect".
   */
  autoStart(clipPort: number): Promise<AutoStartState>;
  /**
   * First-time pairing, fully discovered via mDNS. The system "Pair device with
   * pairing code" dialog must be open. Pairs with `code`, self-grants
   * WRITE_SECURE_SETTINGS, then connects + deploys. Resolves "ready".
   */
  pairAuto(code: string, clipPort: number): Promise<'ready'>;
  /**
   * Force-wake a stalled ADB call (autoStart/pairAuto/connect/…) by closing the underlying adb
   * session. Runs on the module's default queue so it's reachable even while those calls are
   * stuck on the dedicated ADB queue — call this before giving up on a timed-out `autoStart` so
   * "Try Again" doesn't depend on the stuck call ever returning on its own.
   */
  cancelAdb(): Promise<void>;
  /** true once we hold WRITE_SECURE_SETTINGS (can self-toggle wireless debugging). */
  hasSecureSettings(): Promise<boolean>;
  /** deep-link to Developer options so the user can open the pairing dialog. */
  openWirelessDebuggingSettings(): Promise<void>;
  /** send text down to the shell process to set the system clipboard. */
  writeClipboard(text: string): Promise<void>;
  /** adb-free liveness probe of the on-device clipboard daemon (localhost socket). */
  isDaemonAlive(): Promise<boolean>;
  /**
   * persist connection config and (re)connect the native link to the Mac. `key` is the 32-byte
   * pairing secret (base64) used by the E2E ClipCodec. `url` may be empty for LAN-only. The LAN
   * params drive the relay-less path: `lanEnabled` + `lanPort` (0 = LAN off) and an optional
   * `lanHost` manual seed (the Mac is otherwise found over mDNS).
   */
  setRelay(
    url: string,
    token: string,
    room: string,
    key: string,
    peerName: string | null,
    lanEnabled: boolean,
    lanPort: number,
    lanHost: string | null,
  ): Promise<void>;
  /** send a remote action to the Mac over the relay (e.g. "lock"). Needs the service running. */
  sendCommand(action: string): Promise<void>;
  /** enable/disable the BLE presence beacon (Mac auto-locks when this phone leaves). Persisted. */
  setProximityAdvertise(enabled: boolean): Promise<void>;
  /** whether the presence beacon is enabled (persisted, default false). */
  getProximityAdvertise(): Promise<boolean>;
  /** whether we hold the Nearby Devices (BLUETOOTH_ADVERTISE) permission. */
  hasNearbyDevicesPermission(): Promise<boolean>;
  /** request the Nearby Devices permission (Android 12+); resolves whether granted. */
  requestNearbyDevicesPermission(): Promise<boolean>;
  /** unpair: forget the persisted relay config and disconnect the native WS. */
  clearRelay(): Promise<void>;
  /** current relay state, retained natively (the service may have connected before the app). */
  relayGetStatus(): Promise<RelayEvent>;
  /** look for a newer release; fetches its APK in the background when automatic download is on */
  checkAppUpdate(): Promise<AppUpdateCheck>;
  /** fetch (or resume) the pending release's APK now, whatever the automatic-download setting */
  downloadAppUpdate(): Promise<AppUpdateState>;
  /** open the system installer for the downloaded, verified APK (the user confirms there); false when none is ready */
  installAppUpdate(): Promise<boolean>;
  /** the pending native update as last seen (persisted natively — survives restarts) */
  getAppUpdateState(): Promise<AppUpdateState>;
  /** whether the service checks for / downloads native updates by itself (persisted, default true) */
  getAutoUpdate(): Promise<boolean>;
  setAutoUpdate(enabled: boolean): Promise<void>;
  /** rehearsal only: point the release feed at a local server (debuggable builds; null clears) */
  setUpdateFeedForTesting(url: string | null): Promise<void>;
  /** the persisted file-transfer history, newest first (survives restarts and the JS runtime). */
  getFileHistory(): Promise<FileTransferEntry[]>;
  clearFileHistory(): Promise<void>;
  /** open a received file (its `uri`) in the app that handles its type; false if none can. */
  openFile(uri: string, mime: string): Promise<boolean>;
  /** show the system file picker and send what is picked (several files allowed). */
  pickFiles(): Promise<void>;
  /** show the system folder picker and send the folder, keeping its structure. */
  pickFolder(): Promise<void>;
  /** re-send a failed/cancelled `retryable` entry (resumes if the Mac still holds the partial). */
  retryFileSend(id: string): Promise<void>;
  /** stop the outgoing batch (what the progress notification's Cancel does). */
  cancelFileSend(): Promise<void>;
  /** give up on a file that waits for the local network (its row becomes cancelled). */
  cancelWaitingFile(id: string): Promise<void>;
  /** files from the Mac that stopped part way, newest first (absent in APKs older than QUIC file transfer: feature-detect it). */
  getPartialFiles(): Promise<PartialFile[]>;
  /** delete one of them; false when it is gone or arriving again right now. */
  clearPartialFile(id: string): Promise<boolean>;
  /** hide/show the FGS notification's status-bar icon (re-posts on a MIN/LOW importance channel). */
  setStatusNotificationVisible(visible: boolean): Promise<void>;
  /** whether the status-bar icon is currently shown (persisted, default true). */
  getStatusNotificationVisible(): Promise<boolean>;
  /** whether the FGS notification can be shown (POST_NOTIFICATIONS, Android 13+). */
  hasPostNotifications(): Promise<boolean>;
  /** request POST_NOTIFICATIONS; re-posts the service notification once granted. */
  requestPostNotifications(): Promise<boolean>;
  /** whether the user granted "Notification access" (lets the listener mirror notifications to the Mac). */
  hasNotificationAccess(): Promise<boolean>;
  /** open the system "Notification access" screen so the user can grant the listener. */
  openNotificationAccessSettings(): Promise<void>;
  /** whether captured notifications are forwarded to the Mac (persisted, default true). */
  getNotificationForwarding(): Promise<boolean>;
  /** pause/resume mirroring notifications to the Mac without revoking the system access grant. */
  setNotificationForwarding(enabled: boolean): Promise<void>;
  /** launcher apps for the per-app mirroring picker, sorted by label. Icons are cached
   *  file:// PNG URIs (null if an icon couldn't be rasterized). */
  getInstalledApps(): Promise<InstalledApp[]>;
  /** the per-app mirroring filter: mode + both package sets (persisted, survives unpair). */
  getNotifAppFilter(): Promise<NotifAppFilter>;
  /** persist the per-app mirroring filter; the notification listener reads it live per post. */
  setNotifAppFilter(mode: NotifFilterMode, include: string[], exclude: string[]): Promise<void>;
  /** whether we hold both READ_SMS and READ_CONTACTS (read texts + resolve sender names). */
  hasSmsAccess(): Promise<boolean>;
  /** request READ_SMS + READ_CONTACTS (see {@link PermissionRequestResult}). Syncs on grant. */
  requestSmsAccess(): Promise<PermissionRequestResult>;
  /** whether SMS messages are forwarded to the Mac (persisted, default true). */
  getSmsForwarding(): Promise<boolean>;
  /** pause/resume mirroring SMS to the Mac without revoking the OS permission. */
  setSmsForwarding(enabled: boolean): Promise<void>;
  /** whether the now-playing media is mirrored to the Mac (persisted, default **false**). Absent in
   *  binaries older than the media feature — feature-detect before calling. */
  getMediaForwarding(): Promise<boolean>;
  /** turn media mirroring (and the Mac's controls) on/off. Needs notification access, never ADB. */
  setMediaForwarding(enabled: boolean): Promise<void>;
  /** force an immediate SMS (re)sync to the Mac (used right after granting access). */
  syncSms(): Promise<void>;
  /** whether we hold SEND_SMS (requested lazily, on the first reply attempt). */
  hasSendSmsAccess(): Promise<boolean>;
  /** request SEND_SMS (see {@link PermissionRequestResult}); granted means replies can be sent. */
  requestSendSmsAccess(): Promise<PermissionRequestResult>;
  /** open this app's system App-info page, where a permission Android won't prompt for can be granted by hand. */
  openAppSettings(): Promise<void>;
  /** whether the app is exempt from battery optimizations (more resilient FGS). */
  hasIgnoreBatteryOptimizations(): Promise<boolean>;
  /** open the system dialog to request battery-optimization exemption. */
  requestIgnoreBatteryOptimizations(): Promise<void>;
  /** true if a pairing key already exists on disk. */
  isPaired(): Promise<boolean>;
  /** last telemetry received FROM the Mac (e.g. battery level + charging), or null. Retained
   *  natively across the JS-runtime gap so the UI can seed before the next push. */
  getMacStat(): Promise<StatEvent | null>;
  /** retained history of clips received FROM the Mac (newest-first), across the JS-runtime gap. */
  getClipHistory(): Promise<ClipEvent[]>;
  /** clear the retained Mac-clip history buffer. */
  clearClipHistory(): Promise<void>;
  /** snapshot of the in-app log ring buffer (oldest first), retained across the JS gap. */
  getLogs(): Promise<string[]>;
  /** clear the in-app log ring buffer. */
  clearLogs(): Promise<void>;
  /**
   * why Android last ended this app's process, newest first (`ApplicationExitInfo`: LOW_MEMORY,
   * CRASH, ANR, USER_REQUESTED, …). Absent in APKs built before the diagnostics work — callers
   * feature-detect (`typeof SelfAdb.getExitReasons === 'function'`).
   */
  getExitReasons(limit: number): Promise<ExitReason[]>;
  /**
   * is QUIC usable right now, and if not why; the session's state and its last outcome in plain words (stage 1.8). Absent in APKs built
   * before it — callers feature-detect (`typeof SelfAdb.getQuicStatus === 'function'`).
   */
  getQuicStatus(): Promise<QuicStatus>;
  /** debug builds only (a release build ignores it): run the on-device QUIC echo check against the Mac. */
  runQuicSelfTest(mode: QuicSelfTestMode): Promise<void>;
  /**
   * fetch the privileged daemon's own on-device log + a liveness/socket probe.
   * (Re)connects adb over mDNS, self-enabling wireless debugging if permitted.
   */
  readDaemonLog(): Promise<string>;
  /** kill the detached daemon (requires adb connected). */
  killDaemon(): Promise<string>;
  /**
   * kill + redeploy the daemon so a rebuilt `clipboard-agent.dex` is actually loaded (a live
   * daemon survives app reinstall, so autoStart would otherwise reuse the old code). Returns a
   * human-readable status string. Needs wireless debugging (self-enabled if permitted).
   */
  restartDaemon(clipPort: number): Promise<string>;
  /** detach the bridge but LEAVE the daemon running (survives app death). */
  stop(): Promise<void>;
}

export default requireNativeModule<SelfAdbModule>('SelfAdb');
