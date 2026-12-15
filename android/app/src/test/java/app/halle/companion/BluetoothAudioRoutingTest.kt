package app.halle.companion

import android.Manifest
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.AudioDeviceInfoBuilder

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BluetoothAudioRoutingTest {
    @Test fun manifestDeclaresBluetoothAndModifyAudioPermissions() {
        val app = RuntimeEnvironment.getApplication()
        val info = app.packageManager.getPackageInfo(app.packageName, PackageManager.GET_PERMISSIONS)
        val perms = info.requestedPermissions.orEmpty().toSet()
        assertTrue("Expected BLUETOOTH_CONNECT in manifest", Manifest.permission.BLUETOOTH_CONNECT in perms)
        assertTrue("Expected MODIFY_AUDIO_SETTINGS in manifest", Manifest.permission.MODIFY_AUDIO_SETTINGS in perms)
    }

    @Test fun api31SkipsBluetoothRoutingSilentlyWithoutPermission() {
        val app = RuntimeEnvironment.getApplication()
        val audioManager = app.getSystemService(AudioManager::class.java)!!
        val btSco = AudioDeviceInfoBuilder.newBuilder().setType(AudioDeviceInfo.TYPE_BLUETOOTH_SCO).build()
        shadowOf(audioManager).setAvailableCommunicationDevices(listOf(btSco))

        val router = RecordingBluetoothAudioRouter(
            audioManager = audioManager,
            hasBluetoothConnectPermission = { false },
            sdkInt = 34,
        )

        assertFalse(router.syncRoute())
        assertFalse(router.isBluetoothRouteActive)
        assertNull(audioManager.communicationDevice)
    }

    @Test fun api31RoutesToBluetoothHeadsetAndClearsOnDisconnectOrDeactivate() {
        val app = RuntimeEnvironment.getApplication()
        val audioManager = app.getSystemService(AudioManager::class.java)!!
        val speaker = AudioDeviceInfoBuilder.newBuilder().setType(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER).build()
        val btSco = AudioDeviceInfoBuilder.newBuilder().setType(AudioDeviceInfo.TYPE_BLUETOOTH_SCO).build()
        val bleHeadset = AudioDeviceInfoBuilder.newBuilder().setType(AudioDeviceInfo.TYPE_BLE_HEADSET).build()
        shadowOf(audioManager).setAvailableCommunicationDevices(listOf(speaker, btSco, bleHeadset))

        val router = RecordingBluetoothAudioRouter(
            audioManager = audioManager,
            hasBluetoothConnectPermission = { true },
            sdkInt = 34,
        )

        assertTrue(router.syncRoute())
        assertTrue(router.isBluetoothRouteActive)
        assertEquals(AudioDeviceInfo.TYPE_BLE_HEADSET, audioManager.communicationDevice?.type)

        // Disconnect BLE headset, leaving only SCO -> re-routes to SCO.
        shadowOf(audioManager).setAvailableCommunicationDevices(listOf(speaker, btSco))
        assertTrue(router.syncRoute())
        assertEquals(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, audioManager.communicationDevice?.type)

        // Disconnect all Bluetooth -> clears communication device back to default mic.
        shadowOf(audioManager).setAvailableCommunicationDevices(listOf(speaker))
        assertFalse(router.syncRoute())
        assertFalse(router.isBluetoothRouteActive)
        assertNull(audioManager.communicationDevice)

        // Reconnect and then explicitly deactivate (e.g. pause or stop).
        shadowOf(audioManager).setAvailableCommunicationDevices(listOf(speaker, btSco))
        assertTrue(router.syncRoute())
        assertEquals(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, audioManager.communicationDevice?.type)
        router.deactivate()
        assertFalse(router.isBluetoothRouteActive)
        assertNull(audioManager.communicationDevice)
    }

    @Test fun legacyApiRoutesViaBluetoothScoAndStopsCleanly() {
        val app = RuntimeEnvironment.getApplication()
        val audioManager = app.getSystemService(AudioManager::class.java)!!
        val btSco = AudioDeviceInfoBuilder.newBuilder().setType(AudioDeviceInfo.TYPE_BLUETOOTH_SCO).build()
        shadowOf(audioManager).setInputDevices(listOf(btSco))

        val router = RecordingBluetoothAudioRouter(
            audioManager = audioManager,
            hasBluetoothConnectPermission = { true },
            sdkInt = 30,
        )

        assertTrue(router.syncRoute())
        assertTrue(router.isBluetoothRouteActive)
        @Suppress("DEPRECATION")
        assertTrue(audioManager.isBluetoothScoOn)

        router.deactivate()
        assertFalse(router.isBluetoothRouteActive)
        @Suppress("DEPRECATION")
        assertFalse(audioManager.isBluetoothScoOn)
    }
}
