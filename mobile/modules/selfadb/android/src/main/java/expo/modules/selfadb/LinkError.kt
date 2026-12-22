package expo.modules.selfadb

/**
 * Why a socket to the Mac or the relay failed, in words that are safe to log and to show.
 *
 * A network exception's message names the other end (`Failed to connect to /<address>:<port>`,
 * `Unable to resolve host "<relay>"`), so it is never passed on. What a bug report needs is kept: the exception
 * class, plus the errno, HTTP status or "timeout" when the message (or a cause's) has one. Pure, JVM-testable.
 */
internal object LinkError {
  private val ERRNO = Regex("""\bE[A-Z]{4,14}\b(?= \()""")
  private val HTTP = Regex("""but was '(\d{3})\b""")
  private const val MAX_CAUSES = 5

  fun describe(t: Throwable): String {
    val kind = t.javaClass.simpleName.ifEmpty { "Exception" }
    val detail = generateSequence(t) { it.cause }.take(MAX_CAUSES).mapNotNull { hint(it.message ?: "") }.firstOrNull()
    return if (detail == null) kind else "$kind, $detail"
  }

  private fun hint(message: String): String? =
    ERRNO.find(message)?.value
      ?: HTTP.find(message)?.let { "HTTP ${it.groupValues[1]}" }
      ?: "timeout".takeIf { message.contains("timed out", ignoreCase = true) || message.contains("timeout", ignoreCase = true) }
}
