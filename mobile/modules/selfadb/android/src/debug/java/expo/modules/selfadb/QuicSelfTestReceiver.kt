package expo.modules.selfadb

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import androidx.core.content.ContextCompat
import expo.modules.selfadb.quic.CaptureService

/**
 * Debug builds only (the `src/debug` source set): lets `mobile/scripts/quic-device-test.sh` start the on-device QUIC self-test with
 * `adb shell am broadcast -n <package>/expo.modules.selfadb.QuicSelfTestReceiver -a expo.modules.selfadb.QUIC_SELFTEST --es tamper fp`.
 * The foreground service is not exported, so `adb` cannot start it directly. A running service is asked straight away; otherwise it
 * is started with the same action.
 */
class QuicSelfTestReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return
    if (intent.action == ClipForegroundService.ACTION_QUIC_STATUS) {
      ClipForegroundService.instance?.logQuicStatus()
      return
    }
    if (intent.action == ClipForegroundService.ACTION_LAN_DISCOVERY) {
      ClipForegroundService.instance?.debugSetDiscovery(intent.getBooleanExtra("on", true))
      return
    }
    if (intent.action == "expo.modules.selfadb.HOTSPOT_PROBE") {
      when (intent.getStringExtra("what")) {
        "interfaces" -> HotspotProbe.interfaces(context)
        "find" -> HotspotProbe.find(context)
        "cost" -> HotspotProbe.cost(context)
        "reach" -> HotspotProbe.reach(context, intent.getStringExtra("mac") ?: "")
      }
      return
    }
    // Stage 2b.6: the app's Lock button without its screen (the dev build's screen needs Metro).
    if (intent.action == "expo.modules.selfadb.LOCK_MAC") {
      ClipForegroundService.instance?.sendCmd("lock")
      return
    }
    // Stage 3.1: a capture nobody agreed to. Our own check refuses it; `--ez force true` skips that and leaves the refusing to Android.
    if (intent.action == "expo.modules.selfadb.CAPTURE_BARE") {
      if (intent.getBooleanExtra("force", false)) CaptureService.launch(context, 0, null) else CaptureService.start(context, 0, null)
      return
    }
    if (intent.action == "expo.modules.selfadb.CAPTURE_STATUS") {
      ClipBus.log("capture-probe: capturing=${CaptureService.isCapturing}")
      return
    }
    // A virtual display that draws nowhere: only a projection that has one is ended by the lock screen.
    if (intent.action == "expo.modules.selfadb.CAPTURE_DISPLAY") {
      probeDisplay = CaptureService.current?.createVirtualDisplay("ltm-probe", 320, 640, 160, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, null, null, null)
      ClipBus.log("capture-probe: display=${probeDisplay != null}")
      return
    }
    // Presses a button of one of our own notifications, exactly as a tap does: `--ei id 1007 --es title Decline`.
    if (intent.action == "expo.modules.selfadb.NOTIF_ACTION") {
      val shown = context.getSystemService(NotificationManager::class.java).activeNotifications.firstOrNull { it.id == intent.getIntExtra("id", 0) }
      val button = shown?.notification?.actions?.singleOrNull { it.title == intent.getStringExtra("title") }
      ClipBus.log("notif-probe: button found=${button != null}")
      button?.actionIntent?.send()
      return
    }
    if (intent.action == "expo.modules.selfadb.CAPTURE_END") {
      CaptureService.stop()
      return
    }
    if (intent.action == "expo.modules.selfadb.MEDIA_FAKE") {
      FakeMedia.start(context, intent.getLongExtra("delay", 3_000L))
      return
    }
    if (intent.action == "expo.modules.selfadb.MEDIA_FAKE_STOP") {
      FakeMedia.stop()
      return
    }
    if (intent.action == ClipForegroundService.ACTION_SEND_FILE) {
      intent.getStringExtra("name")?.let { ClipForegroundService.instance?.debugSendFile(it) }
      return
    }
    if (intent.action == "expo.modules.selfadb.SEND_FOLDER") {
      intent.getStringExtra("name")?.let { ClipForegroundService.instance?.debugSendFolder(it) }
      return
    }
    if (intent.action == "expo.modules.selfadb.CANCEL_SEND") {
      if (ClipForegroundService.instance != null) ClipForegroundService.cancelTransfer(context)
      return
    }
    if (intent.action == "expo.modules.selfadb.CANCEL_RECEIVE") {
      ClipForegroundService.instance?.debugCancelReceive()
      return
    }
    if (intent.action == "expo.modules.selfadb.PARTIALS") {
      ClipForegroundService.instance?.debugLogPartials()
      return
    }
    if (intent.action == "expo.modules.selfadb.QUIC_FILE_PULL") {
      val id = intent.getStringExtra("id") ?: return
      ClipForegroundService.instance?.debugPullFile(intent.getLongExtra("size", 0L), id)
      return
    }
    if (intent.action == "expo.modules.selfadb.QUIC_FILE_PUSH") {
      val id = intent.getStringExtra("id") ?: return
      ClipForegroundService.instance?.debugPushFile(intent.getLongExtra("size", 0L), id)
      return
    }
    if (intent.action == ClipForegroundService.ACTION_LAN_STATUS) {
      ClipForegroundService.instance?.debugLogLink()
      return
    }
    if (intent.action == ClipForegroundService.ACTION_LAN_FORGET) {
      ClipForegroundService.instance?.debugForgetLan()
      return
    }
    if (intent.action != ClipForegroundService.ACTION_QUIC_SELFTEST) return
    val tamper = intent.getStringExtra(ClipForegroundService.EXTRA_TAMPER)
    val running = ClipForegroundService.instance
    if (running != null) {
      running.runQuicSelfTest(tamper)
    } else {
      ContextCompat.startForegroundService(
        context,
        Intent(context, ClipForegroundService::class.java).setAction(ClipForegroundService.ACTION_QUIC_SELFTEST)
          .putExtra(ClipForegroundService.EXTRA_TAMPER, tamper),
      )
    }
  }

  private companion object {
    /** Kept, or it would be released with the garbage. */
    var probeDisplay: VirtualDisplay? = null
  }
}
