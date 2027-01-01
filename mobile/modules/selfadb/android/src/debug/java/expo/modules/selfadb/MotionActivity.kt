package expo.modules.selfadb

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Rect
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import kotlin.random.Random

/**
 * Debug builds only (stage 3.3): something for the encoder to work on, the same pattern stage 0.8 measured with. A full-screen field of random 8x8
 * colour blocks that moves with every frame (hard to encode, and always the same), or stands completely still.
 *
 *   adb shell am start -n <package>/expo.modules.selfadb.MotionActivity --es mode motion|still --es turn portrait|landscape|reverse --ei hz 60
 *
 * Started again it changes the running one. `turn` is asked of Android by this activity alone; the phone's own rotation setting is not touched. So is `hz`, the
 * panel's refresh rate while this is in front (0 = let Android choose).
 */
class MotionActivity : Activity() {
  private lateinit var field: Field

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    field = Field(this)
    setContentView(field)
    window.insetsController?.hide(WindowInsets.Type.systemBars())
    apply(intent)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    apply(intent)
  }

  private fun apply(intent: Intent) {
    intent.getStringExtra("mode")?.let { field.moving = it == "motion" }
    if (intent.hasExtra("hz")) window.attributes = window.attributes.apply { preferredRefreshRate = intent.getIntExtra("hz", 0).toFloat() }
    requestedOrientation = when (intent.getStringExtra("turn")) {
      "portrait" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
      "landscape" -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
      "reverse" -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
      else -> return
    }
  }

  private class Field(context: Context) : View(context) {
    var moving = false
      set(value) {
        field = value
        invalidate()
      }
    private var offset = 0
    private val tile = Random(42).let { random ->
      val blocks = IntArray(SIDE * SIDE) { Color.rgb(random.nextInt(256), random.nextInt(256), random.nextInt(256)) }
      Bitmap.createScaledBitmap(Bitmap.createBitmap(blocks, SIDE, SIDE, Bitmap.Config.ARGB_8888), SIDE * 8, SIDE * 8, false)
    }

    override fun onDraw(canvas: Canvas) {
      if (moving) offset = (offset + 9) % tile.height
      for (x in 0 until width step tile.width) for (y in -offset until height step tile.height) {
        canvas.drawBitmap(tile, null, Rect(x, y, x + tile.width, y + tile.height), null)
      }
      if (moving) postInvalidateOnAnimation()
    }
  }

  private companion object {
    const val SIDE = 128
  }
}
