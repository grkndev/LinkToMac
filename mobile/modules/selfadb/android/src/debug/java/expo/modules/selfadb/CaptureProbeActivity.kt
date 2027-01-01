package expo.modules.selfadb

import android.app.Activity
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import expo.modules.selfadb.quic.CaptureService

/**
 * Debug builds only (stage 3.1): shows Android's own consent screen and hands its answer to [CaptureService], so the service can
 * be tried before the real request from the Mac exists (stage 3.2). `adb shell am start -n <package>/expo.modules.selfadb.CaptureProbeActivity`.
 */
class CaptureProbeActivity : Activity() {
  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0 || savedInstanceState != null) {
      finish()
      return
    }
    val manager = getSystemService(MediaProjectionManager::class.java)
    @Suppress("DEPRECATION")
    startActivityForResult(
      if (Build.VERSION.SDK_INT >= 34) manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
      else manager.createScreenCaptureIntent(),
      1,
    )
  }

  @Deprecated("Deprecated in Java")
  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    ClipBus.log("capture-probe: answer ${if (resultCode == RESULT_OK) "yes" else "no"}")
    CaptureService.start(this, resultCode, data)
    finish()
  }
}
