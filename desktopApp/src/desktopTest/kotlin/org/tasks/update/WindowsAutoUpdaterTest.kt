package org.tasks.update

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.tasks.di.Platform

class WindowsAutoUpdaterTest {
    @Test
    fun comparesNumericReleaseVersions() {
        assertTrue(compareVersions("15.11", "15.9.1") > 0)
        assertTrue(compareVersions("16.0", "15.11") > 0)
        assertTrue(compareVersions("15.10", "15.11") < 0)
    }

    @Test
    fun ignoresInsignificantTrailingZeroes() {
        assertEquals(0, compareVersions("15.11", "15.11.0"))
    }

    @Test
    fun checksumAssetNameIncludesInstallerExtension() {
        assertEquals(
            "tasks-org-windows-x64-15.13.msi.sha256",
            checksumAssetName("tasks-org-windows-x64-15.13.msi"),
        )
        assertEquals(
            "tasksorg-llc-tasks-org_15.13.0_amd64.deb.sha256",
            checksumAssetName("tasksorg-llc-tasks-org_15.13.0_amd64.deb"),
        )
    }

    @Test
    @Test
    fun parseVersionFromTagAcceptsAnyPrefix() {
        assertEquals("15.16", parseVersionFromTag("windows-v15.16"))
        assertEquals("15.18", parseVersionFromTag("v15.18"))
        assertEquals("15.18.1", parseVersionFromTag("desktop-15.18.1"))
        assertNull(parseVersionFromTag("nightly"))
    }

    @Test
    fun installerAssetNameMatchesPublishedAssets() {
        assertEquals(
            "tasks-org-windows-x64-15.16.msi",
            installerAssetName(Platform.WINDOWS, "amd64", "15.16"),
        )
        assertNull(installerAssetName(Platform.WINDOWS, "aarch64", "15.16"))
        assertEquals(
            "tasksorg-llc-tasks-org_15.16.0_amd64.deb",
            installerAssetName(Platform.LINUX, "x86_64", "15.16"),
        )
        assertEquals(
            "tasksorg-llc-tasks-org_15.16.0_arm64.deb",
            installerAssetName(Platform.LINUX, "aarch64", "15.16"),
        )
        assertNull(installerAssetName(Platform.MAC, "aarch64", "15.16"))
        assertNull(installerAssetName(Platform.LINUX, "riscv64", "15.16"))
    }

    @Test
    fun onlyMsiAndDebChannelsAutoUpdate() {
        assertTrue(autoUpdateEligible(
            Platform.WINDOWS, "C:\\Program Files\\Tasks.org\\Tasks.exe", emptyMap()))
        assertFalse(autoUpdateEligible(
            Platform.WINDOWS,
            "C:\\Program Files\\WindowsApps\\TasksOrg_15.16_x64__x\\Tasks.exe",
            emptyMap()))
        assertFalse(autoUpdateEligible(
            Platform.WINDOWS, "C:\\Users\\saki\\Downloads\\Tasks\\Tasks.exe", emptyMap()))
        assertTrue(autoUpdateEligible(
            Platform.LINUX, "/usr/lib/tasks-org/bin/Tasks", emptyMap()))
        assertFalse(autoUpdateEligible(
            Platform.LINUX, "/tmp/.mount_Tasks/usr/bin/Tasks",
            mapOf("APPIMAGE" to "/home/saki/Tasks.AppImage")))
        assertFalse(autoUpdateEligible(
            Platform.LINUX, "/home/saki/tasks-org/bin/Tasks", emptyMap()))
        assertFalse(autoUpdateEligible(
            Platform.MAC, "/Applications/Tasks.app/Contents/MacOS/Tasks", emptyMap()))
    }
}
