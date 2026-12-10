package orbit.protocol

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put

enum class DeviceKind(val wire: String) {
    MAC("mac"), PHONE("phone"), TABLET("tablet");
    companion object { fun fromWire(s: String) = entries.firstOrNull { it.wire == s } ?: throw IllegalArgumentException("bad kind $s") }
}

/** One file in an offer. `kind` is reserved (always "file"); text and URLs ride top-level in `drop_offer`. */
data class OfferedFile(val fid: String, val name: String, val size: Long, val sha256: String, val kind: String = "file")

data class DropResult(val fid: String, val ok: Boolean)

/** Control-channel message (PROTOCOL.md §3). Unknown `t` values decode to [Unknown] and are ignored. */
sealed class Message {
    data class Hello(val id: String, val name: String, val kind: DeviceKind, val v: Int, val caps: List<String>, val model: String? = null) : Message()
    data class PairProof(val mac: String) : Message()
    data class Ping(val ts: Long) : Message()
    data class Pong(val ts: Long) : Message()
    data class AudioOffer(val sid: String, val rate: Int, val ch: Int, val fmt: String, val frameMs: Int) : Message()
    data class AudioAccept(val sid: String, val udpPort: Int, val key: String, val salt: String) : Message()
    data class AudioStop(val sid: String) : Message()
    data class FileOffer(val fid: String, val name: String, val size: Long, val sha256: String) : Message()
    data class FileAccept(val fid: String, val port: Int) : Message()
    data class FileReject(val fid: String, val reason: String) : Message()
    data class FileDone(val fid: String, val ok: Boolean) : Message()
    data class DropOffer(val did: String, val items: List<OfferedFile>, val text: String?, val url: String?) : Message()
    data class DropAccept(val did: String, val port: Int) : Message()
    data class DropDecline(val did: String) : Message()
    data class DropDone(val did: String, val results: List<DropResult>) : Message()
    data class ScreenOffer(val sid: String, val codec: String, val w: Int, val h: Int, val fps: Int) : Message()
    data class ScreenAccept(val sid: String, val port: Int) : Message()
    data class ScreenStop(val sid: String) : Message()
    data class KeyframeReq(val sid: String) : Message()
    data class ScreenClock(val sid: String, val sentUs: Long, val phoneUs: Long? = null) : Message()
    data class ScreenControl(val sid: String, val enabled: Boolean) : Message()
    data class DeskShare(val sid: String, val enabled: Boolean) : Message()
    data class ScreenInput(
        val sid: String, val action: String, val x: Int? = null, val y: Int? = null,
        val endX: Int? = null, val endY: Int? = null, val text: String? = null,
    ) : Message()
    data object Unpair : Message()
    data class Error(val code: String, val msg: String) : Message()
    data object Unknown : Message()

    /** The JSON object, before serialization. [Unknown] encodes as `t:"unknown"` like the reference. */
    fun toJson(): JsonObject = buildJsonObject {
        when (this@Message) {
            is Hello -> {
                put("t", "hello"); put("id", id); put("name", name); put("kind", kind.wire); put("v", v)
                put("caps", buildJsonArray { caps.forEach { add(JsonPrimitive(it)) } })
                model?.let { put("model", it) }
            }
            is PairProof -> { put("t", "pair_proof"); put("mac", mac) }
            is Ping -> { put("t", "ping"); put("ts", ts) }
            is Pong -> { put("t", "pong"); put("ts", ts) }
            is AudioOffer -> { put("t", "audio_offer"); put("sid", sid); put("rate", rate); put("ch", ch); put("fmt", fmt); put("frame_ms", frameMs) }
            is AudioAccept -> { put("t", "audio_accept"); put("sid", sid); put("udp_port", udpPort); put("key", key); put("salt", salt) }
            is AudioStop -> { put("t", "audio_stop"); put("sid", sid) }
            is FileOffer -> { put("t", "file_offer"); put("fid", fid); put("name", name); put("size", size); put("sha256", sha256) }
            is FileAccept -> { put("t", "file_accept"); put("fid", fid); put("port", port) }
            is FileReject -> { put("t", "file_reject"); put("fid", fid); put("reason", reason) }
            is FileDone -> { put("t", "file_done"); put("fid", fid); put("ok", ok) }
            is DropOffer -> {
                put("t", "drop_offer"); put("did", did)
                put("items", buildJsonArray { items.forEach { add(buildJsonObject { put("fid", it.fid); put("name", it.name); put("size", it.size); put("sha256", it.sha256); put("kind", it.kind) }) } })
                text?.let { put("text", it) }; url?.let { put("url", it) }
            }
            is DropAccept -> { put("t", "drop_accept"); put("did", did); put("port", port) }
            is DropDecline -> { put("t", "drop_decline"); put("did", did) }
            is DropDone -> { put("t", "drop_done"); put("did", did); put("results", buildJsonArray { results.forEach { add(buildJsonObject { put("fid", it.fid); put("ok", it.ok) }) } }) }
            is ScreenOffer -> { put("t", "screen_offer"); put("sid", sid); put("codec", codec); put("w", w); put("h", h); put("fps", fps) }
            is ScreenAccept -> { put("t", "screen_accept"); put("sid", sid); put("port", port) }
            is ScreenStop -> { put("t", "screen_stop"); put("sid", sid) }
            is KeyframeReq -> { put("t", "keyframe_req"); put("sid", sid) }
            is ScreenClock -> {
                put("t", "screen_clock"); put("sid", sid); put("sent_us", sentUs)
                phoneUs?.let { put("phone_us", it) }
            }
            is ScreenControl -> { put("t", "screen_control"); put("sid", sid); put("enabled", enabled) }
            is DeskShare -> { put("t", "desk_share"); put("sid", sid); put("enabled", enabled) }
            is ScreenInput -> {
                put("t", "screen_input"); put("sid", sid)
                put("input", buildJsonObject {
                    put("action", action)
                    x?.let { put("x", it) }; y?.let { put("y", it) }
                    endX?.let { put("endX", it) }; endY?.let { put("endY", it) }
                    text?.let { put("text", it) }
                })
            }
            Unpair -> put("t", "unpair")
            is Error -> { put("t", "error"); put("code", code); put("msg", msg) }
            Unknown -> put("t", "unknown")
        }
    }

    /** UTF-8 JSON with sorted keys, so the bytes are deterministic (golden vectors). */
    fun jsonBytes(): ByteArray = SortedJson.write(toJson()).toByteArray(Charsets.UTF_8)

    /** Length-prefixed frame ready to write to the control channel. */
    fun framed(): ByteArray = Frame.encode(jsonBytes())

    companion object {
        /** Throws on malformed JSON or a missing/mistyped field of a known type; callers ignore such frames (PROTOCOL.md). */
        fun decode(json: ByteArray): Message {
            val o = Json.parseToJsonElement(json.toString(Charsets.UTF_8)).jsonObject
            fun s(k: String) = o.getValue(k).jsonPrimitive.also { require(it.isString) { "$k not a string" } }.content
            fun i(k: String) = o.getValue(k).jsonPrimitive.int
            fun l(k: String) = o.getValue(k).jsonPrimitive.long
            fun optS(k: String) = (o[k] as? JsonPrimitive)?.takeIf { it !is JsonNull && it.isString }?.content
            val t = (o["t"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: ""
            return when (t) {
                "hello" -> Hello(s("id"), s("name"), DeviceKind.fromWire(s("kind")), i("v"),
                    o["caps"]?.takeIf { it !is JsonNull }?.jsonArray?.map { it.jsonPrimitive.content } ?: emptyList(), optS("model"))
                "pair_proof" -> PairProof(s("mac"))
                "ping" -> Ping(l("ts"))
                "pong" -> Pong(l("ts"))
                "audio_offer" -> AudioOffer(s("sid"), i("rate"), i("ch"), s("fmt"), i("frame_ms"))
                "audio_accept" -> AudioAccept(s("sid"), i("udp_port"), s("key"), s("salt"))
                "audio_stop" -> AudioStop(s("sid"))
                "file_offer" -> FileOffer(s("fid"), s("name"), l("size"), s("sha256"))
                "file_accept" -> FileAccept(s("fid"), i("port"))
                "file_reject" -> FileReject(s("fid"), s("reason"))
                "file_done" -> FileDone(s("fid"), o.getValue("ok").jsonPrimitive.boolean)
                "drop_offer" -> DropOffer(s("did"),
                    o["items"]?.takeIf { it !is JsonNull }?.jsonArray?.map { e ->
                        val it = e.jsonObject
                        OfferedFile(it.getValue("fid").jsonPrimitive.content, it.getValue("name").jsonPrimitive.content,
                            it.getValue("size").jsonPrimitive.long, it.getValue("sha256").jsonPrimitive.content,
                            it["kind"]?.takeIf { k -> k !is JsonNull }?.jsonPrimitive?.content ?: "file")
                    } ?: emptyList(), optS("text"), optS("url"))
                "drop_accept" -> DropAccept(s("did"), i("port"))
                "drop_decline" -> DropDecline(s("did"))
                "drop_done" -> DropDone(s("did"), o.getValue("results").jsonArray.map {
                    val r = it.jsonObject; DropResult(r.getValue("fid").jsonPrimitive.content, r.getValue("ok").jsonPrimitive.boolean) })
                "screen_offer" -> ScreenOffer(s("sid"), s("codec"), i("w"), i("h"), i("fps"))
                "screen_accept" -> ScreenAccept(s("sid"), i("port"))
                "screen_stop" -> ScreenStop(s("sid"))
                "keyframe_req" -> KeyframeReq(s("sid"))
                "screen_clock" -> ScreenClock(s("sid"), o.getValue("sent_us").jsonPrimitive.long, o["phone_us"]?.jsonPrimitive?.long)
                "screen_control" -> ScreenControl(s("sid"), o.getValue("enabled").jsonPrimitive.boolean)
                "desk_share" -> DeskShare(s("sid"), o.getValue("enabled").jsonPrimitive.boolean)
                "screen_input" -> {
                    val input = o.getValue("input").jsonObject
                    fun coord(key: String) = input[key]?.jsonPrimitive?.int
                    ScreenInput(s("sid"), input.getValue("action").jsonPrimitive.content,
                        coord("x"), coord("y"), coord("endX"), coord("endY"), input["text"]?.jsonPrimitive?.contentOrNull)
                }
                "unpair" -> Unpair
                "error" -> Error(s("code"), s("msg"))
                else -> Unknown
            }
        }
    }
}

/** Compact JSON writer with sorted object keys, no `/` escaping and non-ASCII left as raw UTF-8: what Foundation's `.sortedKeys, .withoutEscapingSlashes` emits. */
internal object SortedJson {
    fun write(e: JsonElement): String = StringBuilder().also { write(e, it) }.toString()

    private fun write(e: JsonElement, sb: StringBuilder) {
        when (e) {
            is JsonNull -> sb.append("null")
            is JsonPrimitive -> if (e.isString) quote(e.content, sb) else sb.append(e.content)
            is JsonArray -> { sb.append('['); e.forEachIndexed { n, x -> if (n > 0) sb.append(','); write(x, sb) }; sb.append(']') }
            is JsonObject -> {
                sb.append('{')
                e.entries.sortedBy { it.key }.forEachIndexed { n, (k, v) -> if (n > 0) sb.append(','); quote(k, sb); sb.append(':'); write(v, sb) }
                sb.append('}')
            }
        }
    }

    private fun quote(s: String, sb: StringBuilder) {
        sb.append('"')
        for (c in s) when {
            c == '"' -> sb.append("\\\"")
            c == '\\' -> sb.append("\\\\")
            c == '\n' -> sb.append("\\n")
            c == '\r' -> sb.append("\\r")
            c == '\t' -> sb.append("\\t")
            c == '\b' -> sb.append("\\b")
            c == '\u000c' -> sb.append("\\f")
            c < ' ' -> sb.append("\\u00").append("0123456789abcdef"[c.code shr 4]).append("0123456789abcdef"[c.code and 15])
            else -> sb.append(c)
        }
        sb.append('"')
    }
}
