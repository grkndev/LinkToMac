package expo.modules.selfadb

import expo.modules.selfadb.quic.CrossResume
import expo.modules.selfadb.quic.QuicFileReceiver
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Resume across the WebSocket and QUIC paths (plan stage 2.7): runs the `cross_resume` section of `protocol-vectors/quic-control.json`; the
 * Mac's `CrossResumeTests` runs the same file. Also pins what no vector can: the two constants are the app's own.
 */
class CrossResumeVectorTest {
  private fun doc(): JSONObject {
    val dir = requireNotNull(System.getProperty("vectors.dir")) { "vectors.dir not set (see build.gradle)" }
    return JSONObject(File(dir, "quic-control.json").readText())
  }

  private fun cases(): List<JSONObject> {
    val all = doc().getJSONObject("cross_resume").getJSONArray("cases")
    return (0 until all.length()).map { all.getJSONObject(it) }
  }

  @Test fun theVectorFileHasTheCasesThisSuiteRuns() {
    assertEquals(23, cases().size)
    assertTrue(cases().any { it.getString("kind") == "quic_to_ws" })
    assertTrue(cases().any { it.getString("kind") == "ws_to_quic" })
  }

  @Test fun crossResumeVectors() {
    for (c in cases()) {
      val name = c.getString("name")
      when (c.getString("kind")) {
        "quic_to_ws" -> {
          val length = c.getLong("length")
          assertEquals(name, c.getLong("expect_quic_have"), CrossResume.quicHave(length))
          assertEquals(name, c.getLong("expect_ws_chunks"), CrossResume.chunks(length).toLong())
        }
        "ws_to_quic" -> {
          val chunks = c.getInt("chunks")
          assertEquals(name, c.getLong("expect_bytes"), CrossResume.bytes(chunks))
          assertEquals(name, c.getLong("expect_quic_have"), CrossResume.quicHaveFromChunks(chunks))
        }
        else -> throw AssertionError("unknown kind in $name")
      }
    }
  }

  @Test fun theConstantsAreTheOnesTheTwoPathsReallyUseAndTheFileSays() {
    assertEquals(FileFrame.CHUNK_RAW_BYTES.toLong(), CrossResume.CHUNK_BYTES)
    assertEquals(QuicFileReceiver.BLOCK, CrossResume.QUIC_BLOCK)
    val values = doc().getJSONObject("constants").getJSONObject("values")
    assertEquals(CrossResume.CHUNK_BYTES, values.getLong("ws_chunk_bytes"))
    assertEquals(CrossResume.QUIC_BLOCK, values.getLong("quic_block_bytes"))
  }

  @Test fun nothingIsEverNegativeOrBeyondWhatWasGiven() {
    assertEquals(0L, CrossResume.bytes(-3))
    assertEquals(0L, CrossResume.quicHave(-1))
    var length = 0L
    while (length <= 5_000_000) {
      val chunks = CrossResume.chunks(length)
      assertTrue(CrossResume.bytes(chunks) <= CrossResume.quicHave(length))
      assertTrue(CrossResume.quicHave(length) <= length)
      length += 7_919
    }
  }
}
