package cl.villagranquiroz.mgliff

import android.content.SharedPreferences
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONObject
import uniffi.mgliff_core.ClientKey
import uniffi.mgliff_core.KnownHostKey
import uniffi.mgliff_core.Side
import uniffi.mgliff_core.generateClientKey

/** How this device uses a computer. */
enum class Use {
    /** See and drive its screen. */
    CONTROL,

    /** Be one more screen of it. */
    EXTRA_SCREEN,
}

/** `user@host` or `user@host:port`, as Gliff takes it everywhere. */
data class Address(val user: String, val host: String, val port: Int?) {
    companion object {
        fun parse(text: String): Address? {
            val trimmed = text.trim()
            val at = trimmed.lastIndexOf('@')
            if (at <= 0 || trimmed.any { it.isWhitespace() }) return null
            var host = trimmed.substring(at + 1)
            var port: Int? = null
            // An IPv6 address has colons of its own: with a port it needs brackets.
            val bracketed = host.startsWith("[") && !host.endsWith("]")
            if (host.count { it == ':' } == 1 || (bracketed && ':' in host)) {
                port = host.substringAfterLast(':').toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
                host = host.substringBeforeLast(':')
            }
            if (host.isEmpty()) return null
            return Address(trimmed.substring(0, at), host, port)
        }
    }
}

data class TrustedKey(val port: Int, val key: String)

data class Machine(
    val id: String = UUID.randomUUID().toString(),
    val name: String = "",
    val address: String = "",
    val side: Side = Side.RIGHT,
    val trustedKeys: List<TrustedKey> = emptyList(),
) {
    val title get() = name.ifEmpty { address }

    fun trusting(key: TrustedKey) = copy(trustedKeys = trustedKeys.filter { it.port != key.port } + key)

    fun toJson(): JSONObject = JSONObject()
        .put("id", id)
        .put("name", name)
        .put("address", address)
        .put("side", side.name)
        .put(
            "trustedKeys",
            JSONArray(trustedKeys.map { JSONObject().put("port", it.port).put("key", it.key) }),
        )

    companion object {
        fun fromJson(json: JSONObject): Machine {
            val keys = json.getJSONArray("trustedKeys")
            return Machine(
                json.getString("id"),
                json.getString("name"),
                json.getString("address"),
                Side.valueOf(json.getString("side")),
                (0 until keys.length()).map {
                    val key = keys.getJSONObject(it)
                    TrustedKey(key.getInt("port"), key.getString("key"))
                },
            )
        }
    }
}

/** What becomes of the list when [machine] is saved. */
fun List<Machine>.with(machine: Machine): List<Machine> {
    val old = find { it.id == machine.id } ?: return this + machine
    // Another computer has other keys.
    val moved = Address.parse(old.address)?.host != Address.parse(machine.address)?.host
    val new = if (moved) machine.copy(trustedKeys = emptyList()) else machine
    return map { if (it.id == machine.id) new else it }
}

/** The computers this device knows, kept in the app's preferences. */
class MachineStore(private val preferences: SharedPreferences) {
    var machines by mutableStateOf(load())
        private set

    fun put(machine: Machine) = save(machines.with(machine))

    fun remove(machine: Machine) = save(machines.filter { it.id != machine.id })

    private fun save(new: List<Machine>) {
        machines = new
        preferences.edit { putString("machines", JSONArray(new.map { it.toJson() }).toString()) }
    }

    private fun load(): List<Machine> {
        val saved = JSONArray(preferences.getString("machines", null) ?: "[]")
        return (0 until saved.length()).map { Machine.fromJson(saved.getJSONObject(it)) }
    }
}

/**
 * The key this device logs in with. It never leaves the device: what is on
 * disk is encrypted with one the system's key store does not give out.
 */
class DeviceKey(private val preferences: SharedPreferences) {
    @Synchronized
    fun load(): ClientKey {
        val saved = preferences.getString("private", null)
        val public = preferences.getString("public", null)
        if (saved != null && public != null) return ClientKey(decrypt(saved), public)
        val key = generateClientKey("mGliff-${Build.MODEL.replace(' ', '-')}")
        preferences.edit(commit = true) {
            putString("private", encrypt(key.privateKey))
            putString("public", key.publicKey)
        }
        return key
    }

    private fun wrappingKey(): SecretKey {
        val store = KeyStore.getInstance(STORE).apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val purposes = KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        val spec = KeyGenParameterSpec.Builder(ALIAS, purposes)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE).run {
            init(spec)
            generateKey()
        }
    }

    private fun encrypt(text: String): String {
        val cipher = Cipher.getInstance(CIPHER).apply { init(Cipher.ENCRYPT_MODE, wrappingKey()) }
        return Base64.encodeToString(cipher.iv + cipher.doFinal(text.toByteArray()), Base64.NO_WRAP)
    }

    private fun decrypt(text: String): String {
        val bytes = Base64.decode(text, Base64.NO_WRAP)
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, bytes, 0, IV))
        return String(cipher.doFinal(bytes, IV, bytes.size - IV))
    }

    private companion object {
        const val STORE = "AndroidKeyStore"
        const val ALIAS = "device-key"
        const val CIPHER = "AES/GCM/NoPadding"
        const val IV = 12
    }
}

fun TrustedKey.core() = KnownHostKey(port.toUShort(), key)
