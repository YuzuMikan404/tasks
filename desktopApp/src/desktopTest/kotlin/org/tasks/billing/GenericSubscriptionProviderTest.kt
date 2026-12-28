package org.tasks.billing

import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class GenericSubscriptionProviderTest {
    private val provider = GenericSubscriptionProvider()

    @Test
    fun everySurfaceReportsTheSameGenericEntitlement() = runBlocking {
        val fromFlow = provider.subscription.first()
        assertEquals("desktop_generic", fromFlow?.sku)
        assertEquals(fromFlow, provider.current)
        assertFalse(provider.current.isTasksSubscription)
        assertTrue(provider.awaitVerification())
        assertTrue(provider.checkTier())
        assertFalse(provider.googleTasksRequiresPro)
        assertNull(provider.getFormattedPrice("desktop_generic"))
    }
}
