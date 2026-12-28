package org.tasks.billing

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf

/**
 * Fork-only subscription provider for this independently distributed desktop
 * build. It unlocks premium features locally without creating or
 * impersonating a Tasks.org Cloud subscription: [SubscriptionInfo] is never
 * a Tasks.org subscription, and every surface (flow, current, tier check,
 * sync verification) reports the same generic entitlement so the UI and
 * sync cannot disagree.
 */
class GenericSubscriptionProvider : SubscriptionProvider {
    override val subscription: Flow<SubscriptionProvider.SubscriptionInfo?> =
        flowOf(GENERIC_INFO)

    override val current: SubscriptionProvider.SubscriptionInfo = GENERIC_INFO

    override suspend fun getFormattedPrice(sku: String): String? = null

    override suspend fun awaitVerification(): Boolean = true

    override suspend fun checkTier(): Boolean = true

    override val googleTasksRequiresPro: Boolean = false

    companion object {
        val GENERIC_INFO = SubscriptionProvider.SubscriptionInfo(
            sku = "desktop_generic",
            isMonthly = false,
            isTasksSubscription = false,
        )
    }
}
