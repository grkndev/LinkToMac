package expo.modules.selfadb.quic

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Handler
import android.os.Looper
import expo.modules.selfadb.ClipBus
import expo.modules.selfadb.ClipForegroundService
import expo.modules.selfadb.R

/**
 * The phone's side of "show me your screen" (QUIC plan, stage 3.2): asks the user with a notification, and ties the capture and the
 * QUIC session together so that neither outlives the other.
 *
 *   the Mac asks → [ask]: a notification → the user taps it → [CastConsentActivity] → Android's own consent → [consentResult]
 *     → [CaptureService] starts → the Mac's request is accepted → the session opens → [ScreenEncoder] draws from the capture
 *
 * A notification and not the consent screen itself, because Android does not let an app that is not in front open an activity. The request
 * is accepted only once the capture really runs, so the Mac never opens a session for a screen that does not come.
 *
 * The manager calls from its own thread; everything here happens on the main one.
 */
class CastPrompt(
  private val context: Context,
  /** `QuicManager.userAnswered`: the second argument runs when the yes came too late. */
  private val answer: (yes: Boolean, tooLate: () -> Unit) -> Unit,
  /** Ends the session: the phone's user stopped sharing. */
  private val endSession: () -> Unit,
  /** Tells the Mac something about the picture (`QuicManager.sendSessionLine`). */
  private val tell: (CastState) -> Unit,
  /** Where the encoded screen goes. */
  private val picture: FrameSink,
) : CaptureService.Watcher {
  private enum class Phase { Idle, Asking, Starting, Sharing }

  private val main = Handler(Looper.getMainLooper())
  private var phase = Phase.Idle
  private var screen: CastConsentActivity? = null
  private var encoder: ScreenEncoder? = null

  val isAsking: Boolean get() = phase == Phase.Asking

  // ---- from the session ----

  fun ask() {
    main.post {
      phase = Phase.Asking
      CaptureService.watcher = this
      notifications().notify(NOTIF_ID, question())
    }
  }

  fun stopAsking() {
    main.post {
      if (phase == Phase.Asking) phase = Phase.Idle
      notifications().cancel(NOTIF_ID)
      screen?.giveUp()
    }
  }

  fun sessionEnded() {
    main.post {
      if (phase != Phase.Sharing) return@post
      phase = Phase.Idle
      stopPicture()
      CaptureService.stop()
    }
  }

  /** Only now the encoder: before the session is open there is nowhere for a picture to go. */
  fun sessionOpened(wish: VideoWish) {
    main.post {
      val projection = CaptureService.current
      if (phase != Phase.Sharing || projection == null || encoder != null) return@post
      // It tried again by itself before it says so.
      val fresh = ScreenEncoder(projection, context.resources.displayMetrics.densityDpi, wish, picture) {
        main.post { CaptureService.stop(CastState.End.FAILED) }
      }
      encoder = fresh
      CaptureService.onScreenSize = fresh::screenIs
      var visible = true // what the Mac takes for granted
      CaptureService.onVisible = {
        if (it != visible) {
          visible = it
          ClipBus.log(if (it) "cast: the app is on the screen again" else "cast: the app left the screen")
          tell(CastState(visible = it))
        }
      }
      CaptureService.screenSize(context).let { fresh.screenIs(it.x, it.y) }
    }
  }

  /** Whoever shows the picture needs a whole frame: it just began to watch, or it lost one. */
  fun requestKeyFrame() {
    main.post { encoder?.requestKeyFrame() }
  }

  /** See `ScreenEncoder.wishIs`. */
  fun wishIs(wish: VideoWish) {
    main.post { encoder?.wishIs(wish) }
  }

  /** Debug builds, see `ScreenEncoder.loseEncoder`. */
  internal fun loseEncoder() {
    main.post { encoder?.loseEncoder() }
  }

  private fun stopPicture() {
    CaptureService.onScreenSize = null
    CaptureService.onVisible = null
    encoder?.stop()
    encoder = null
  }

  // ---- from the user ----

  fun decline() {
    main.post { if (phase == Phase.Asking) refuse() }
  }

  /** What Android's consent screen returned. False: nobody is asking any more. */
  fun consentResult(resultCode: Int, consent: Intent?): Boolean {
    if (phase != Phase.Asking) return false
    phase = Phase.Starting
    if (CaptureService.start(context, resultCode, consent) != CaptureStart.Verdict.Start) refuse()
    return true
  }

  fun opened(activity: CastConsentActivity) {
    screen = activity
  }

  fun closed(activity: CastConsentActivity) {
    if (screen === activity) screen = null
  }

  private fun refuse() {
    phase = Phase.Idle
    ClipBus.log("cast: declined")
    answer(false) {}
  }

  // ---- from the capture ----

  override fun onCaptureStarted() {
    if (phase != Phase.Starting) return
    phase = Phase.Sharing
    ClipBus.log("cast: sharing")
    answer(true) {
      ClipBus.log("cast: the yes came too late")
      sessionEnded()
    }
  }

  override fun onCaptureEnded(because: CastState.End?) {
    when (phase) {
      Phase.Starting -> refuse()
      Phase.Sharing -> {
        phase = Phase.Idle
        stopPicture()
        if (because == null) {
          endSession()
        } else {
          // Closing the connection throws away what is still on its way, so the reason gets a moment to arrive. Nothing is captured any more.
          tell(CastState(end = because))
          main.postDelayed({ endSession() }, REASON_MS)
        }
      }
      else -> {}
    }
  }

  // ---- the notification ----

  private fun notifications() = context.getSystemService(NotificationManager::class.java)

  private fun question(): Notification {
    notifications().createNotificationChannel(
      NotificationChannel(CHANNEL, "Screen sharing requests", NotificationManager.IMPORTANCE_HIGH),
    )
    val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    val open = PendingIntent.getActivity(
      context, 0, Intent(context, CastConsentActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), flags,
    )
    val decline = PendingIntent.getService(
      context, REQ_DECLINE, Intent(context, ClipForegroundService::class.java).setAction(ClipForegroundService.ACTION_CAST_DECLINE), flags,
    )
    return Notification.Builder(context, CHANNEL)
      .setContentTitle("Your Mac wants to see this screen")
      .setContentText("Tap to choose what happens")
      .setSmallIcon(R.drawable.ic_stat_link)
      .setContentIntent(open)
      .setDeleteIntent(decline) // swiped away: that is a no, and the Mac need not wait for it
      .addAction(Notification.Action.Builder(Icon.createWithResource(context, R.drawable.ic_stat_link), "Decline", decline).build())
      .setTimeoutAfter(QuicHandshake.DEFAULT_ACCEPT_TIMEOUT_MS + 5_000) // normally [stopAsking] is first
      .build()
  }

  private companion object {
    const val CHANNEL = "linktomac_cast_request"

    /** 1001 to 1006 are taken (`ClipForegroundService`, `CaptureService`). */
    const val NOTIF_ID = 1007
    const val REQ_DECLINE = 1007

    /** Many times what a line needs on the same Wi-Fi. One that comes too late costs only the better sentence. */
    const val REASON_MS = 200L
  }
}
