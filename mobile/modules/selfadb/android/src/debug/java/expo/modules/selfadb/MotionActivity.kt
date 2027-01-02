package expo.modules.selfadb

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import kotlin.math.max
import kotlin.math.sin
import kotlin.random.Random

/**
 * Debug builds only (stage 3.3): something for the encoder to work on, the same pattern stage 0.8 measured with. A full-screen field of random 8x8
 * colour blocks that moves with every frame (hard to encode, and always the same), or stands completely still. Or `page`: a list with text, round
 * pictures and cards that somebody scrolls. The blocks cannot be made smaller than about 3 Mbit/s whatever the encoder is told, which no real screen
 * does, so quality on a slow link is measured with the page (stage 3.5).
 *
 *   adb shell am start -n <package>/expo.modules.selfadb.MotionActivity --es mode motion|still|page --es turn portrait|landscape|reverse --ei hz 60
 *
 * `--es close yes` ends it and takes its task away, as swiping the app out of the list does (stage 3.7).
 * `--es secure on|off` (stage 3.7): a window that may not be captured, like a banking app's (`FLAG_SECURE`): the Mac sees black.
 *
 * Started again it changes the running one. `turn` is asked of Android by this activity alone; the phone's own rotation setting is not touched. So is `hz`, the
 * panel's refresh rate while this is in front (0 = let Android choose).
 */
class MotionActivity : Activity() {
  private lateinit var field: Field
  private lateinit var page: Page

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    field = Field(this)
    page = Page(this)
    setContentView(field)
    window.insetsController?.hide(WindowInsets.Type.systemBars())
    apply(intent)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    apply(intent)
  }

  private fun apply(intent: Intent) {
    intent.getStringExtra("mode")?.let {
      val wanted: View = if (it == "page") page else field
      if (wanted.parent == null) setContentView(wanted)
      field.moving = it == "motion"
    }
    if (intent.getStringExtra("close") == "yes") {
      finishAndRemoveTask()
      return
    }
    when (intent.getStringExtra("secure")) {
      "on" -> window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
      "off" -> window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }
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

  private class Page(context: Context) : View(context) {
    private val words = "the phone shows its screen on the desk while somebody reads and scrolls through a long list of letters and pictures".split(" ")
    private val row = 260f
    private val title = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 46f; color = Color.BLACK; isFakeBoldText = true }
    private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 38f; color = Color.DKGRAY }
    private val shape = Paint(Paint.ANTI_ALIAS_FLAG)
    private var at = 0f
    private var tick = 0

    override fun onDraw(canvas: Canvas) {
      canvas.drawColor(Color.rgb(246, 246, 250))
      // A thumb: it pushes, lets go, rests for a moment, pushes again.
      tick++
      at += 60f * max(0.0, sin(tick / 40.0)).toFloat()
      var i = (at / row).toInt()
      while (i * row - at < height) {
        val y = i * row - at
        val random = Random(i)
        shape.color = Color.WHITE
        canvas.drawRoundRect(24f, y + 12f, width - 24f, y + row - 12f, 36f, 36f, shape)
        shape.color = Color.HSVToColor(floatArrayOf(random.nextFloat() * 360, 0.6f, 0.85f))
        canvas.drawCircle(130f, y + row / 2, 62f, shape)
        canvas.drawText(List(3) { words[random.nextInt(words.size)] }.joinToString(" "), 230f, y + 90f, title)
        repeat(2) { line -> canvas.drawText(List(7) { words[random.nextInt(words.size)] }.joinToString(" "), 230f, y + 145f + line * 50f, text) }
        i++
      }
      postInvalidateOnAnimation()
    }
  }

  private companion object {
    const val SIDE = 128
  }
}
