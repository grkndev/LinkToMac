package expo.modules.selfadb.quic

import android.app.Activity
import android.content.Intent
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import expo.modules.selfadb.ClipForegroundService

/**
 * Shows Android's screen-capture consent for the Mac's request and hands the answer to [CastPrompt]. Invisible itself (the same shape as
 * `InstallActivity`): it exists because only an activity can ask, and because the capture service may go to the foreground only while
 * something of ours is in front. Opened by the request's notification.
 *
 * Only the whole screen is offered; sharing a single app changes the picture's size and comes with stage 3.7.
 */
class CastConsentActivity : Activity() {
  private val prompt: CastPrompt? get() = ClipForegroundService.instance?.castPrompt

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    if (savedInstanceState != null) { // recreated: the first one's question died with it
      finish()
      return
    }
    val asking = prompt?.takeIf { it.isAsking }
    if (asking == null) {
      gone()
      return
    }
    asking.opened(this)
    val manager = getSystemService(MediaProjectionManager::class.java)
    @Suppress("DEPRECATION")
    startActivityForResult(
      if (Build.VERSION.SDK_INT >= 34) manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
      else manager.createScreenCaptureIntent(),
      REQ_CONSENT,
    )
  }

  /** The Mac stopped asking: take Android's screen down too. */
  fun giveUp() {
    finishActivity(REQ_CONSENT)
    finish()
  }

  @Deprecated("Deprecated in Java")
  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    if (requestCode != REQ_CONSENT || isFinishing) return
    if (prompt?.consentResult(resultCode, data) == true) finish() else gone()
  }

  private fun gone() {
    Toast.makeText(this, "Your Mac is no longer asking", Toast.LENGTH_SHORT).show()
    finish()
  }

  override fun onDestroy() {
    prompt?.closed(this)
    super.onDestroy()
  }

  private companion object {
    const val REQ_CONSENT = 1
  }
}
