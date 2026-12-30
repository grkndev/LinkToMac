package expo.modules.selfadb

import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

/**
 * The platform-free half of the self-updater: what a GitHub release looks like to us, how versions
 * compare, how a half-downloaded file resumes, and the persisted state record. Kept free of
 * `Context` so it is covered by plain JVM tests (`AppUpdateTest`); [AppUpdater] is the part that
 * touches the network, the filesystem and the package manager.
 */

/** The native-update facts we need from a GitHub release. */
data class ReleaseInfo(
  /** `tag_name` without a leading `v` ("0.12.0"). */
  val version: String,
  val notes: String?,
  /** The release page — the fallback when there is no APK asset. */
  val pageUrl: String?,
  val apkUrl: String?,
  /** Asset size in bytes, 0 when unknown. */
  val apkSize: Long,
  /** Lower-case hex SHA-256 from the asset's `digest`, null when GitHub didn't report one. */
  val sha256: String?,
)

enum class UpdateState { IDLE, DOWNLOADING, READY, FAILED }

/** What a check may do on its own with a newer version it found. The person's own tap on Download is never held back by this. */
enum class AutoDownload(val logWord: String) {
  START("started"),

  /** The network has a data limit (mobile data, or somebody's hotspot): say that there is an update and leave the 180 MB to the person. */
  HOLD_METERED("held, data limit"),

  /** Switched off, nothing to fetch, or a development build, which could never install the release APK. */
  NO("no"),
}

/** Everything persisted about the pending update, so the service and the JS side agree across restarts. */
data class UpdateRecord(
  val release: ReleaseInfo?,
  val state: UpdateState = UpdateState.IDLE,
  /** 0..100 while [UpdateState.DOWNLOADING]. */
  val progress: Int = 0,
  /** The verified APK, when [UpdateState.READY]. */
  val path: String? = null,
  val error: String? = null,
  /**
   * False for a failure another attempt can't fix (the file downloaded fine but isn't a valid update
   * for this install: wrong package, wrong key, bad checksum). The periodic check then stops
   * re-downloading the same version every few hours; an explicit tap on Download still tries.
   */
  val retryable: Boolean = true,
  /** Found on a network with a data limit, so it was not fetched on its own ([AutoDownload.HOLD_METERED]). */
  val heldForData: Boolean = false,
) {
  fun toJson(): String = JSONObject().apply {
    put("state", state.name)
    put("progress", progress)
    put("path", path ?: JSONObject.NULL)
    put("error", error ?: JSONObject.NULL)
    put("retryable", retryable)
    put("heldForData", heldForData)
    release?.let {
      put(
        "release",
        JSONObject().apply {
          put("version", it.version)
          put("notes", it.notes ?: JSONObject.NULL)
          put("pageUrl", it.pageUrl ?: JSONObject.NULL)
          put("apkUrl", it.apkUrl ?: JSONObject.NULL)
          put("apkSize", it.apkSize)
          put("sha256", it.sha256 ?: JSONObject.NULL)
        },
      )
    }
  }.toString()

  /** The shape JS receives (module events + `checkAppUpdate`). `url` is the APK, else the release page. */
  fun toMap(): Map<String, Any?> = mapOf(
    "state" to state.name.lowercase(),
    "version" to release?.version,
    "notes" to release?.notes,
    "url" to (release?.apkUrl ?: release?.pageUrl),
    "downloadable" to (release?.apkUrl != null),
    "progress" to progress,
    "error" to error,
    "size" to (release?.apkSize ?: 0L).toDouble(),
    "heldForData" to heldForData,
  )

  companion object {
    fun fromJson(raw: String?): UpdateRecord {
      if (raw.isNullOrBlank()) return UpdateRecord(null)
      return try {
        val o = JSONObject(raw)
        val r = o.optJSONObject("release")
        UpdateRecord(
          release = r?.let {
            ReleaseInfo(
              version = it.getString("version"),
              notes = it.optStringOrNull("notes"),
              pageUrl = it.optStringOrNull("pageUrl"),
              apkUrl = it.optStringOrNull("apkUrl"),
              apkSize = it.optLong("apkSize", 0),
              sha256 = it.optStringOrNull("sha256"),
            )
          },
          state = runCatching { UpdateState.valueOf(o.optString("state")) }.getOrDefault(UpdateState.IDLE),
          progress = o.optInt("progress", 0),
          path = o.optStringOrNull("path"),
          error = o.optStringOrNull("error"),
          retryable = o.optBoolean("retryable", true),
          heldForData = o.optBoolean("heldForData", false),
        )
      } catch (e: Exception) {
        UpdateRecord(null)
      }
    }
  }
}

private fun JSONObject.optStringOrNull(key: String): String? =
  if (isNull(key) || !has(key)) null else optString(key).ifBlank { null }

object UpdateLogic {
  fun autoDownload(wanted: Boolean, hasApk: Boolean, development: Boolean, metered: Boolean): AutoDownload = when {
    !wanted || !hasApk || development -> AutoDownload.NO
    metered -> AutoDownload.HOLD_METERED
    else -> AutoDownload.START
  }

  /**
   * Compare two versions: >0 when [a] is newer than [b], 0 when equal, <0 when older. Tolerates a leading "v" and differing segment counts
   * ("0.2" vs "0.2.0"). A pre-release comes BEFORE its release, in the order of semver: 0.14.0-beta.1 < 0.14.0-beta.2 < 0.14.0-rc.1 < 0.14.0.
   * Without that rule somebody on a beta would never be offered the final version. Mirrors `compareVersions` in
   * `src/features/updates/version.ts`: change both together, the test tables are the same.
   */
  fun compareVersions(a: String, b: String): Int {
    val (coreA, preA) = parseVersion(a)
    val (coreB, preB) = parseVersion(b)
    for (i in 0 until maxOf(coreA.size, coreB.size)) {
      val d = coreA.getOrElse(i) { 0 }.compareTo(coreB.getOrElse(i) { 0 })
      if (d != 0) return d
    }
    if (preA.isEmpty() || preB.isEmpty()) return preB.size.compareTo(preA.size)
    for (i in 0 until minOf(preA.size, preB.size)) {
      val d = compareIdentifiers(preA[i], preB[i])
      if (d != 0) return d
    }
    return preA.size.compareTo(preB.size)
  }

  private fun parseVersion(version: String): Pair<List<Int>, List<String>> {
    val v = version.removePrefix("v").substringBefore('+')
    val core = v.substringBefore('-').split('.').map { seg -> seg.takeWhile { it.isDigit() }.toIntOrNull() ?: 0 }
    return core to v.substringAfter('-', "").split('.').filter { it.isNotEmpty() }
  }

  /** Numbers compare as numbers and come before words; words compare by character. */
  private fun compareIdentifiers(a: String, b: String): Int {
    val na = a.toIntOrNull()
    val nb = b.toIntOrNull()
    return when {
      na != null && nb != null -> na.compareTo(nb)
      na != null -> -1
      nb != null -> 1
      else -> a.compareTo(b)
    }
  }

  /**
   * Read GitHub's `releases/latest` payload. Takes the first `.apk` asset; null when the payload has
   * no usable version (the caller treats that as "check failed", never "up to date").
   */
  fun parseRelease(json: String): ReleaseInfo? {
    return try {
      val o = JSONObject(json)
      val version = o.optString("tag_name").removePrefix("v").trim()
      if (version.isEmpty()) return null
      val assets = o.optJSONArray("assets")
      var apk: JSONObject? = null
      if (assets != null) {
        for (i in 0 until assets.length()) {
          val a = assets.optJSONObject(i) ?: continue
          if (a.optString("name").endsWith(".apk", ignoreCase = true)) {
            apk = a
            break
          }
        }
      }
      ReleaseInfo(
        version = version,
        notes = o.optString("body").trim().ifEmpty { null },
        pageUrl = o.optString("html_url").ifEmpty { null },
        apkUrl = apk?.optString("browser_download_url")?.ifEmpty { null },
        apkSize = apk?.optLong("size", 0) ?: 0,
        sha256 = apk?.optString("digest")?.let(::parseDigest),
      )
    } catch (e: Exception) {
      null
    }
  }

  /** `"sha256:ABC…"` → `"abc…"`; anything else (another algorithm, malformed hex) → null. */
  fun parseDigest(digest: String): String? {
    val hex = digest.removePrefix("sha256:").takeIf { digest.startsWith("sha256:") } ?: return null
    return hex.lowercase().takeIf { it.length == 64 && it.all { c -> c in '0'..'9' || c in 'a'..'f' } }
  }

  /**
   * Where a partial download resumes. A leftover that is already as big as (or bigger than) the
   * whole asset is stale or corrupt — start over rather than ask for a Range past the end.
   */
  fun resumeOffset(part: File, total: Long): Long {
    if (!part.exists()) return 0
    val len = part.length()
    return if (total > 0 && len >= total) 0 else len
  }

  fun sha256Hex(file: File): String {
    val md = MessageDigest.getInstance("SHA-256")
    file.inputStream().use { input ->
      val buf = ByteArray(64 * 1024)
      while (true) {
        val n = input.read(buf)
        if (n < 0) break
        md.update(buf, 0, n)
      }
    }
    return md.digest().joinToString("") { "%02x".format(it) }
  }
}
