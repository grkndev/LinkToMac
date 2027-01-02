package expo.modules.selfadb.quic

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Point
import android.graphics.drawable.Icon
import android.hardware.display.DisplayManager
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.view.Display
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import expo.modules.selfadb.ClipBus
import expo.modules.selfadb.R

/**
 * The foreground service that screen capture needs (QUIC plan, stage 3.1): Android hands out a [MediaProjection] only while a
 * service of type `mediaProjection` runs, and lets that type start only after the user's consent. The order is fixed:
 * consent → [start] → `startForeground` → `getMediaProjection` → `registerCallback`.
 *
 * **Apart from `ClipForegroundService` on purpose.** That one is `START_STICKY` and comes back by itself after a kill, which a
 * capture cannot (the consent is used up), and nothing that goes wrong here may take the clipboard or a file transfer down.
 *
 * **Started with `startService`, never `startForegroundService`.** The latter is a promise to call `startForeground` within
 * seconds. When Android refuses the type that promise cannot be kept, and the system then kills the whole process, sync included.
 *
 * Everything runs on the main thread, and every way to end goes through [end].
 */
class CaptureService : Service() {
  private var projection: MediaProjection? = null

  private val projectionCallback = object : MediaProjection.Callback() {
    /**
     * The user stopped it from the status bar, or the phone was locked (Android 15+). A lock ends only a projection that has a
     * virtual display: one that nobody draws from yet stays alive behind the lock screen.
     */
    override fun onStop() {
      // Android says this before the screen's own news comes, and the Mac is to hear the true reason.
      val off = !getSystemService(PowerManager::class.java).isInteractive
      end("stopped by the system", if (off) CastState.End.SCREEN_OFF else null)
    }

    /** Android 14+: the captured picture has this size now; also told once right after the capture begins. */
    override fun onCapturedContentResize(width: Int, height: Int) {
      onScreenSize?.invoke(width, height)
    }

    /** Android 14+: one app is shared and it left the screen, or came back. Also told once right after the capture begins. */
    override fun onCapturedContentVisibilityChanged(isVisible: Boolean) {
      onVisible?.invoke(isVisible)
    }
  }

  /** The same news before Android 14. */
  private val rotation = object : DisplayManager.DisplayListener {
    override fun onDisplayAdded(displayId: Int) {}
    override fun onDisplayRemoved(displayId: Int) {}
    override fun onDisplayChanged(displayId: Int) {
      if (displayId == Display.DEFAULT_DISPLAY) screenSize(this@CaptureService).let { onScreenSize?.invoke(it.x, it.y) }
    }
  }

  /**
   * Somebody who watches from the Mac does not touch the phone, and its screen would go off by itself. It may dim. Only while sharing: switching the
   * screen off by hand still ends it ([screenOff]).
   */
  @Suppress("DEPRECATION") // the window flag that replaces it needs a window, and a service has none
  private val stayAwake by lazy {
    getSystemService(PowerManager::class.java).newWakeLock(PowerManager.SCREEN_DIM_WAKE_LOCK, "LinkToMac:screen-sharing").apply { setReferenceCounted(false) }
  }

  /**
   * The phone was put away: sharing is over, on every Android version and whether or not a picture is drawn yet. Android itself does this only from
   * version 15 on, only with a lock, and only for a projection with a virtual display (see [projectionCallback]).
   */
  private val screenOff = object : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = end("the screen went off", CastState.End.SCREEN_OFF)
  }

  override fun onBind(intent: Intent?): IBinder? = null

  override fun onCreate() {
    super.onCreate()
    instance = this
  }

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    when (intent?.action) {
      ACTION_START -> if (projection == null) begin(intent)
      ACTION_STOP -> end("stopped from the notification")
      else -> if (projection == null) stopSelf()
    }
    return START_NOT_STICKY // a restart would have no consent
  }

  private fun begin(intent: Intent) {
    try {
      startForeground(NOTIF_ID, buildNotification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
    } catch (e: Exception) {
      // SecurityException without consent, ForegroundServiceStartNotAllowedException from the background.
      ClipBus.log("capture: Android refused the service (${e.javaClass.simpleName})")
      stopSelf()
      watcher?.onCaptureEnded(null)
      return
    }
    val granted = try {
      val consent = IntentCompat.getParcelableExtra(intent, EXTRA_CONSENT, Intent::class.java)
      consent?.let { getSystemService(MediaProjectionManager::class.java).getMediaProjection(intent.getIntExtra(EXTRA_RESULT, 0), it) }
        ?.also { it.registerCallback(projectionCallback, Handler(Looper.getMainLooper())) }
    } catch (e: Exception) {
      ClipBus.log("capture: no projection (${e.javaClass.simpleName})")
      null
    }
    if (granted == null) {
      end("nothing to capture with")
      return
    }
    projection = granted
    ContextCompat.registerReceiver(this, screenOff, IntentFilter(Intent.ACTION_SCREEN_OFF), ContextCompat.RECEIVER_NOT_EXPORTED)
    if (Build.VERSION.SDK_INT < 34) getSystemService(DisplayManager::class.java).registerDisplayListener(rotation, Handler(Looper.getMainLooper()))
    stayAwake.acquire()
    ClipBus.log("capture: started")
    watcher?.onCaptureStarted()
  }

  /** The one way out. Safe to call twice. [because]: what the Mac is told, null for the user's own stop. */
  private fun end(reason: String, because: CastState.End? = null) {
    val ending = projection
    projection = null
    if (ending != null) {
      ending.unregisterCallback(projectionCallback) // our own stop() must not come back as "stopped by the system"
      ending.stop()
      unregisterReceiver(screenOff)
      getSystemService(DisplayManager::class.java).unregisterDisplayListener(rotation)
      stayAwake.release()
    }
    ClipBus.log("capture: ended, $reason")
    stopForeground(STOP_FOREGROUND_REMOVE)
    stopSelf()
    watcher?.onCaptureEnded(because)
  }

  override fun onDestroy() {
    if (projection != null) end("the service was destroyed")
    instance = null
    super.onDestroy()
  }

  private fun buildNotification(): Notification {
    getSystemService(NotificationManager::class.java)
      .createNotificationChannel(NotificationChannel(CHANNEL, "Screen sharing", NotificationManager.IMPORTANCE_LOW))
    val builder = Notification.Builder(this, CHANNEL)
      .setContentTitle("Sharing your screen")
      .setContentText("Your Mac can see what is on this phone")
      .setSmallIcon(R.drawable.ic_stat_link)
      .setOngoing(true)
    // From Android 16 on the system shows a stop button of its own, in the status bar and right next to this notification.
    if (Build.VERSION.SDK_INT < 36) {
      val stop = PendingIntent.getService(
        this, 0, Intent(this, CaptureService::class.java).setAction(ACTION_STOP),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
      )
      builder.addAction(Notification.Action.Builder(Icon.createWithResource(this, R.drawable.ic_stat_link), "Stop", stop).build())
    }
    return builder.build()
  }

  /** Told on the main thread. An end also follows a start that failed, and may come twice. */
  interface Watcher {
    fun onCaptureStarted()
    fun onCaptureEnded(because: CastState.End?)
  }

  companion object {
    /** Who shares what is captured (`CastPrompt`). */
    var watcher: Watcher? = null

    /** Who draws from the capture wants to know when the screen turns. Main thread. */
    var onScreenSize: ((width: Int, height: Int) -> Unit)? = null

    /** Whether the one app that is shared can be seen on the phone. Main thread. */
    var onVisible: ((Boolean) -> Unit)? = null

    /** The whole screen in pixels, the way the phone is held now. */
    fun screenSize(context: Context): Point {
      val size = Point()
      @Suppress("DEPRECATION")
      context.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(size)
      return size
    }

    private const val ACTION_START = "expo.modules.selfadb.CAPTURE_START"
    private const val ACTION_STOP = "expo.modules.selfadb.CAPTURE_STOP"
    private const val EXTRA_RESULT = "result"
    private const val EXTRA_CONSENT = "consent"
    private const val CHANNEL = "linktomac_capture"

    /** 1001 to 1005 and 2000 up belong to `ClipForegroundService`. */
    private const val NOTIF_ID = 1006

    private var instance: CaptureService? = null

    /** The projection held right now, for whoever draws from it. Nobody else stops it: that is [stop]. */
    internal val current: MediaProjection? get() = instance?.projection

    val isCapturing: Boolean get() = current != null

    /**
     * Start capturing with what the system's consent screen returned. Call it from that screen's result, while the activity is
     * still in front: Android does not let this service go to the foreground from the background. Main thread.
     */
    fun start(context: Context, resultCode: Int, consent: Intent?): CaptureStart.Verdict {
      val verdict = CaptureStart.decide(resultCode, consent != null, running = instance != null)
      when (verdict) {
        CaptureStart.Verdict.Start -> launch(context, resultCode, consent)
        CaptureStart.Verdict.NoConsent -> ClipBus.log("capture: not started, no consent")
        CaptureStart.Verdict.Busy -> ClipBus.log("capture: not started, one is running")
      }
      return verdict
    }

    /** Without [CaptureStart]'s check; on its own only for the debug build, which lets Android do the refusing. */
    internal fun launch(context: Context, resultCode: Int, consent: Intent?) {
      try {
        context.startService(
          Intent(context, CaptureService::class.java).setAction(ACTION_START)
            .putExtra(EXTRA_RESULT, resultCode).putExtra(EXTRA_CONSENT, consent),
        )
      } catch (e: Exception) {
        ClipBus.log("capture: could not start the service (${e.javaClass.simpleName})")
        watcher?.onCaptureEnded(null)
      }
    }

    fun stop(because: CastState.End? = null) {
      instance?.end("stopped by the app", because)
    }
  }
}
