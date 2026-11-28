package dev.phonebridge.phonebridge

import android.content.Context

internal object AutomationPreferenceDefaults {
    fun value(key: String): Boolean = when (key) {
        "protectConnectionControls", "tapJitter", "randomControlDelay" -> false
        else -> true
    }
}

internal class AutomationPreferenceState {
    private val restored = mutableMapOf<String, Boolean>()
    fun read(key: String, stored: () -> Boolean): Boolean = restored[key] ?: stored()
    fun save(key: String, value: Boolean, stored: () -> Boolean, write: (Boolean) -> Boolean) {
        val previous = read(key, stored)
        try {
            check(write(value)) { "Could not save automation preference." }
            restored.remove(key)
        } catch (error: Exception) {
            restored[key] = previous
            runCatching { write(previous) }
            throw error
        }
    }
}

/** Global owner preferences. These never grant a computer a connection or control lease. */
object AutomationPreferences {
    private val state = AutomationPreferenceState()
    private fun preferences(context: Context) = context.getSharedPreferences("phonebridge_automation", Context.MODE_PRIVATE)
    private fun read(context: Context, key: String) = state.read(key) { preferences(context).getBoolean(key, AutomationPreferenceDefaults.value(key)) }
    private fun save(context: Context, key: String, value: Boolean) {
        val preferences = preferences(context)
        state.save(key, value, { preferences.getBoolean(key, AutomationPreferenceDefaults.value(key)) }) { preferences.edit().putBoolean(key, it).commit() }
    }
    fun tapJitter(context: Context) = read(context, "tapJitter")
    fun setTapJitter(context: Context, enabled: Boolean) = save(context, "tapJitter", enabled)
    fun randomControlDelay(context: Context) = read(context, "randomControlDelay")
    fun setRandomControlDelay(context: Context, enabled: Boolean) = save(context, "randomControlDelay", enabled)
    fun clipboardAccessEnabled(context: Context): Boolean = read(context, "clipboardAccessEnabled")
    fun setClipboardAccessEnabled(context: Context, enabled: Boolean) = save(context, "clipboardAccessEnabled", enabled)
    /** cyber (default), blue or off; stored apart from the boolean switches. */
    fun controlIndicatorStyle(context: Context): String =
        ControlIndicatorPolicy.normalize(preferences(context).getString("controlIndicatorStyle", null))
    fun setControlIndicatorStyle(context: Context, style: String) {
        require(style in ControlIndicatorPolicy.styles) { "Unknown indicator style." }
        check(preferences(context).edit().putString("controlIndicatorStyle", style).commit()) { "Could not save indicator style." }
    }
    fun protectConnectionControls(context: Context): Boolean = read(context, "protectConnectionControls")
    fun setProtectConnectionControls(context: Context, enabled: Boolean) = save(context, "protectConnectionControls", enabled)
}
