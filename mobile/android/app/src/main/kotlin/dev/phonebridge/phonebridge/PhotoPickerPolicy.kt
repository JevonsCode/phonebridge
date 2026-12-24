package dev.phonebridge.phonebridge

/** Window metadata is a reason to stop, never a grant to inspect or select media. */
object PhotoPickerPolicy {
    private val providers = setOf("com.google.android.providers.media.module", "com.android.providers.media.module",
        "com.android.providers.media", "com.android.photopicker", "com.google.android.photopicker")
    private val documents = setOf("com.google.android.documentsui", "com.android.documentsui")

    fun protects(pkg: String?, activity: String?): Boolean =
        pkg in providers || pkg in documents || (pkg == "com.sec.android.gallery3d" &&
            activity?.contains("pick", ignoreCase = true) == true)

    fun unavailable(picker: Boolean): BridgeFailure = if (picker)
        BridgeFailure("PHOTO_PICKER_HANDOFF",
            "Protected media or file picker. On the phone choose only the requested image in Pictures/PhoneBridge, or cancel. Use phone_wait_for_app_return with the original app and check the result.",
            mapOf("manualAction" to "choose_one_or_cancel"))
    else BridgeFailure("NO_WINDOW",
        "Android exposes no accessible active window. Wait for the transition. If a picker is visible, choose only the requested image locally or cancel, then wait for the original app. Do not use coordinates.",
        mapOf("reason" to "missing_active_root"))
}
