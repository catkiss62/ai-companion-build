package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivacyFilterTest {
    @Test
    fun notificationMetadataDoesNotPreserveCustomTextOrHashIgnoredMessages() {
        val custom = PrivacyFilter.notificationCategory("PRIVATE_IN_CATEGORY")
        assertEquals("other", custom)
        assertEquals("", PrivacyFilter.notificationCategory(""))
        assertEquals("transport", PrivacyFilter.notificationCategory("transport"))
        fun needs(category: String, messaging: Boolean = false, ongoing: Boolean = false,
                  foreground: Boolean = false, grouped: Boolean = false) =
            PrivacyFilter.needsNotificationDigest("com.tencent.mm", category, messaging, ongoing, foreground, grouped)
        assertFalse(PrivacyFilter.needsNotificationDigest("com.microsoft.emmx", "", false, false, false, false))
        assertTrue(PrivacyFilter.needsNotificationDigest("other", "", true, false, false, false))
        assertTrue(needs("msg"))
        assertTrue(needs(""))
        assertTrue(needs(custom, messaging = true))
        assertFalse(needs(custom))
        assertFalse(needs("transport", messaging = true))
        assertFalse(needs("msg", grouped = true))
        assertFalse(needs("msg", ongoing = true))
        assertFalse(needs("msg", foreground = true))
    }

    @Test
    fun `ordinary apps remain eligible for application event filtering`() {
        assertTrue(PrivacyFilter.allowPackage("com.example.gallery"))
        assertFalse(PrivacyFilter.allowPackage("com.aicompanion.localfirst"))
        assertFalse(PrivacyFilter.allowPackage(null))
    }

    @Test
    fun `sensitive application events stay filtered`() {
        for (packageName in listOf(
            "com.example.banking",
            "com.example.wallet",
            "com.example.authenticator",
        )) {
            assertFalse(packageName, PrivacyFilter.allowPackage(packageName))
        }
    }
}
