package expo.modules.selfadb

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import androidx.core.content.ContextCompat
import expo.modules.selfadb.quic.CaptureService
import expo.modules.selfadb.quic.VideoCodec
import expo.modules.selfadb.quic.VideoWish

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
    // Stage 3.3, the encoder: ask for a key frame, start measuring afresh, print what was measured (`--ez steady true`: a gap is a dropped frame).
    if (intent.action == "expo.modules.selfadb.ENC_KEY") {
      ClipForegroundService.instance?.encodeMeter?.keyAsked()
      ClipForegroundService.instance?.castPrompt?.requestKeyFrame()
      return
    }
    // Stage 3.10: how far the wall clock is from the one that stamps the frames, so that the Mac can count a frame's whole way.
    if (intent.action == "expo.modules.selfadb.ENC_CLOCK") {
      ClipBus.log("encoder: CLOCK ${System.currentTimeMillis() * 1000 - System.nanoTime() / 1000}")
      return
    }
    // Stage 3.7: takes the running encoder away, the way the system does when another app needs it.
    if (intent.action == "expo.modules.selfadb.ENC_LOSE") {
      ClipForegroundService.instance?.castPrompt?.loseEncoder()
      return
    }
    // `--es codec hevc --ei max_res 720 --ei fps 60`: another picture within the same consent, to compare settings.
    if (intent.action == "expo.modules.selfadb.ENC_WISH") {
      val codec = VideoCodec.values().firstOrNull { it.wire == intent.getStringExtra("codec") } ?: VideoCodec.H264
      ClipForegroundService.instance?.castPrompt?.wishIs(VideoWish(listOf(codec), intent.getIntExtra("fps", 60), intent.getIntExtra("max_res", 1080)))
      return
    }
    // `--ei seconds 60`: how the quality follows the real network, without a capture (stage 3.5).
    if (intent.action == "expo.modules.selfadb.VIDEO_SYNTH") {
      ClipForegroundService.instance?.debugQuic()?.let { VideoSynth.start(it, intent.getIntExtra("seconds", 60)) }
      return
    }
    if (intent.action == "expo.modules.selfadb.ENC_MARK") {
      ClipForegroundService.instance?.encodeMeter?.restart()
      return
    }
    if (intent.action == "expo.modules.selfadb.ENC_STATS") {
      ClipForegroundService.instance?.encodeMeter?.report(intent.getBooleanExtra("steady", false))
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
}
