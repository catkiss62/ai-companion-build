package com.aicompanion.localfirst

/**
 * Conservative local-first filter. It is intentionally applied before any text is
 * stored as a perception event. A user-editable package allow/deny list is still planned; this hard block is the fail-safe baseline.
 */
object PrivacyFilter {
    private val blockedFragments = listOf(
        "bank", "banking", "wallet", "payment", "paypay", "alipay",
        "password", "passwd", "authenticator", "otp", "sms", "mms",
        "messaging", "credential", "keychain", "keystore",
    )

    fun allowPackage(packageName: String?): Boolean {
        if (packageName.isNullOrBlank()) return false
        val p = packageName.lowercase()
        if (p == "com.aicompanion.localfirst") return false
        return blockedFragments.none { p.contains(it) }
    }

    // Android permits app-defined strings here. Only the categories needed
    // by NotificationActivity and the transport filter may reach storage.
    private val categories = setOf(
        "", "msg", "service", "transport", "progress", "promo",
        "recommendation", "sys", "status",
    )

    fun notificationCategory(category: String): String =
        if (category in categories) category else "other"

    // Keep the empty category distinct from an unknown non-empty one: the
    // former can be a legacy chat app without a declared category.
    private val legacyChatPackages = setOf(
        "com.tencent.mobileqq", "com.tencent.mm", "org.telegram.messenger",
        "com.whatsapp", "com.google.android.apps.messaging",
    )

    fun needsNotificationDigest(
        packageName: String, category: String, messaging: Boolean,
        ongoing: Boolean, foreground: Boolean, groupSummary: Boolean,
    ): Boolean = !ongoing && !foreground && !groupSummary && (
        category == "msg" || (category.isEmpty() && packageName in legacyChatPackages) ||
            (messaging && (category.isEmpty() || category == "other"))
        )

    private val whitespace = Regex("\\s+")

    fun sanitize(text: CharSequence?, max: Int = 500): String {
        val compact = text?.toString()
            ?.replace(whitespace, " ")
            ?.trim()
            .orEmpty()
        return if (compact.length <= max) compact else compact.take(max) + "…"
    }
}
