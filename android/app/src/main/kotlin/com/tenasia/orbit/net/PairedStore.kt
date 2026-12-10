package com.tenasia.orbit.net

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File

/** A paired Mac. `fingerprint` is the full certificate SHA-256, lowercase hex (the TLS pin). */
@Serializable
data class PairedMac(
    val id: String,
    val name: String,
    val fingerprint: String,
    val endpoint: PairedEndpoint? = null,
    val model: String? = null,
)

@Serializable
data class PairedEndpoint(val host: String, val port: Int)

/** Paired Macs as JSON in app-private storage. Every read goes to the file, so edits (run-as, debug tamper) take effect at once. */
class PairedStore(private val file: File) {
    private val json = Json { ignoreUnknownKeys = true; prettyPrint = true }

    @Synchronized fun all(): List<PairedMac> =
        try { json.decodeFromString<List<PairedMac>>(file.readText()) } catch (e: Exception) { emptyList() }

    fun get(id: String): PairedMac? = all().firstOrNull { it.id == id }

    @Synchronized fun upsert(mac: PairedMac) = write(all().filter { it.id != mac.id } + mac)

    @Synchronized fun updateModel(id: String, model: String?) {
        if (model == null || !model.matches(Regex("[A-Za-z]{3,16}[0-9]{1,3},[0-9]{1,3}"))) return
        val macs = all()
        if (macs.any { it.id == id && it.model != model }) {
            write(macs.map { if (it.id == id) it.copy(model = model) else it })
        }
    }

    @Synchronized fun remove(id: String) = write(all().filter { it.id != id })

    private fun write(macs: List<PairedMac>) {
        file.parentFile?.mkdirs()
        val tmp = File(file.path + ".tmp")
        tmp.writeText(json.encodeToString(macs))
        if (!tmp.renameTo(file)) { file.delete(); check(tmp.renameTo(file)) { "cannot write ${file.path}" } }
    }
}
