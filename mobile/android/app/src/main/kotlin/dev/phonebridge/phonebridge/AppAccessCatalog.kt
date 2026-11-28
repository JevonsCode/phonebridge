package dev.phonebridge.phonebridge

import android.content.Context
import android.content.Intent
import android.provider.Settings
import java.text.Collator

/** Only launcher apps are enumerated; existing grants remain visible even after uninstall. */
object AppAccessCatalog {
    fun protectedPackages(context: Context): Set<String> {
        val fixed = setOf("android", "com.android.systemui", "com.android.settings",
            "com.android.permissioncontroller", "com.google.android.permissioncontroller",
            "com.android.packageinstaller", "com.google.android.packageinstaller")
        return fixed + listOf(Settings.ACTION_ACCESSIBILITY_SETTINGS, Settings.ACTION_SETTINGS,
            "android.intent.action.MANAGE_PERMISSIONS").mapNotNull {
            context.packageManager.resolveActivity(Intent(it), 0)?.activityInfo?.packageName
        }
    }

    fun list(context: Context, allowed: List<String>): List<Map<String, Any>> {
        val pm = context.packageManager
        val protected = protectedPackages(context)
        val apps = pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .associate { it.activityInfo.packageName to it.loadLabel(pm).toString() }.toMutableMap()
        // The system share sheet has no launcher icon, so it could never be selected. Without it an
        // AI cannot finish a share flow the owner started; targets still need their own approval.
        shareSheetPackage(context)?.takeIf { it !in protected && it !in apps }?.let {
            apps[it] = AppLanguage.resources(context).getString(R.string.share_sheet)
        }
        val collator = Collator.getInstance()
        return (apps.keys + allowed).map { packageName ->
            mapOf<String, Any>("packageName" to packageName, "name" to (apps[packageName] ?: packageName),
                "installed" to apps.containsKey(packageName), "protected" to (packageName in protected))
        }.sortedWith { a, b -> collator.compare(a["name"] as String, b["name"] as String) }
    }

    /** Installed, selectable apps (including the system share sheet); never protected system surfaces. */
    fun eligiblePackages(context: Context): List<String> = list(context, emptyList())
        .filter { it["protected"] != true && it["installed"] == true }.map { it["packageName"] as String }.distinct()

    fun shareSheetPackage(context: Context): String? = try {
        context.packageManager.resolveActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("image/*"), null), 0)
            ?.activityInfo?.packageName
    } catch (_: Exception) { null }
}
