package com.aicompanion.localfirst

/** Transports reported for this app's default route, including visible VPN transport types. */
internal data class VideoNetworkRoute(
    val vpn: Boolean,
    val wifi: Boolean,
    val cell: Boolean,
) {
    fun allowed(mobile: Boolean) = wifi && !cell || mobile && (wifi || cell || vpn)

    fun waitingReason(mobile: Boolean): String? = when {
        !vpn || allowed(mobile) -> null
        wifi && cell -> "vpn_mixed"
        cell -> "vpn_mobile"
        else -> "vpn_unknown"
    }

    val label: String get() = (if (vpn) "vpn_" else "") + when {
        wifi && cell -> "mixed"
        wifi -> "wifi"
        cell -> "mobile"
        else -> "unknown"
    }

    fun preferMp4(storedFormat: Boolean?, lastSuccess: String?) = storedFormat ?: when (lastSuccess) {
        "mp4" -> true
        "dash" -> false
        else -> vpn
    }
}
