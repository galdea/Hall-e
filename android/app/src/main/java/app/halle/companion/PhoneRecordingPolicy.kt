package app.halle.companion

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.widget.Toast

/** Actions a phone recording can offer. The activities render them; the decisions stay pure and unit-tested. */
internal enum class PhoneRecordingAction { PLAY, SHARE_AUDIO, SHARE_PARTIAL_FILE, RETRY_UPLOAD, CANCEL_UPLOAD, RESUME, STOP, SEND, DELETE }

/** Spanish status line shown once a recording's transcript is confirmed saved and its local `.m4a` audio was auto-cleaned. */
internal const val AUDIO_AUTO_DELETED_COPY_ES = "Transcripción guardada · audio eliminado automáticamente"

internal fun isRecordingInProgress(status: MobileMeetingStatus) =
    status == MobileMeetingStatus.STARTING || status == MobileMeetingStatus.RECORDING || status == MobileMeetingStatus.PAUSED

/** A recorder may still be writing the file, so a recording in progress must be stopped before it is deleted. */
internal fun canDeleteRecording(status: MobileMeetingStatus) = !isRecordingInProgress(status)

/**
 * Home-screen library ("Meetings on this phone"). [playable] means [MobileMeetingStore.playbackUri] resolved a finalized
 * `.m4a`; [partialFile] means only the raw `.m4a.partial` of an interrupted recorder exists. A draft (saved without
 * recording) keeps its Record action and can also be deleted, so a mistaken meeting is never stuck on the phone.
 */
internal fun personalRecordingActions(status: MobileMeetingStatus, playable: Boolean, partialFile: Boolean): List<PhoneRecordingAction> =
    buildList {
        val finished = status == MobileMeetingStatus.RECORDED || status == MobileMeetingStatus.INTERRUPTED
        if (finished && playable) { add(PhoneRecordingAction.PLAY); add(PhoneRecordingAction.SHARE_AUDIO) }
        if (status == MobileMeetingStatus.INTERRUPTED && partialFile) add(PhoneRecordingAction.SHARE_PARTIAL_FILE)
        if (finished || status == MobileMeetingStatus.FAILED || status == MobileMeetingStatus.DRAFT) add(PhoneRecordingAction.DELETE)
    }

/**
 * A phone recording listed under a live account meeting. [playable] is [MobileMeetingStore.completedAudio] != null:
 * a finalized `.m4a`, also for an interrupted recorder that MediaRecorder could still stop. A raw `.m4a.partial` left
 * by a killed process has no MPEG-4 index (MediaRecorder writes it at stop), so it is neither played nor uploaded.
 * Interrupted and failed recordings can always be deleted, so they are never a dead end.
 */
internal fun accountRecordingActions(
    status: MobileMeetingStatus,
    playable: Boolean,
    queued: Boolean,
    uploadProblem: Boolean,
    uploaded: Boolean,
): List<PhoneRecordingAction> = buildList {
    if (playable) add(PhoneRecordingAction.PLAY)
    if (uploadProblem) { add(PhoneRecordingAction.RETRY_UPLOAD); add(PhoneRecordingAction.CANCEL_UPLOAD) }
    if (status == MobileMeetingStatus.PAUSED) add(PhoneRecordingAction.RESUME)
    if (isRecordingInProgress(status)) add(PhoneRecordingAction.STOP)
    else if (playable && !queued && !uploaded) add(PhoneRecordingAction.SEND)
    if (status == MobileMeetingStatus.INTERRUPTED || status == MobileMeetingStatus.FAILED) add(PhoneRecordingAction.DELETE)
}

/** Confirmation text for deleting a recording, or a meeting saved without one, from the home-screen library. */
internal fun personalDeleteMessage(title: String, hasAudio: Boolean, sharedSession: Boolean): String = buildString {
    append(if (hasAudio) "“$title” and its audio file will be removed from this phone. This cannot be undone."
        else "“$title” will be removed from this phone. This cannot be undone.")
    if (hasAudio) append(" Copies you already shared with other apps are not affected.")
    if (sharedSession) append(if (hasAudio) " The shared meeting stays on your paired devices; they never received this audio."
        else " The shared meeting stays on your paired devices.")
}

/** Órbita (Spanish) title for the same confirmation; a draft is a meeting saved without recording. */
internal fun personalDeleteTitleEs(status: MobileMeetingStatus): String =
    if (status == MobileMeetingStatus.DRAFT) "¿Eliminar esta reunión?" else "¿Eliminar esta grabación?"

/** Órbita (Spanish) wording of [personalDeleteMessage]; the same facts, in the same order. */
internal fun personalDeleteMessageEs(title: String, hasAudio: Boolean, sharedSession: Boolean): String = buildString {
    append(if (hasAudio) "Se eliminarán de este teléfono «$title» y su archivo de audio. No se puede deshacer."
        else "Se eliminará «$title» de este teléfono. No se puede deshacer.")
    if (hasAudio) append(" Las copias que ya compartiste con otras apps no se modifican.")
    if (sharedSession) append(if (hasAudio) " La reunión compartida sigue en tus dispositivos vinculados; nunca recibieron este audio."
        else " La reunión compartida sigue en tus dispositivos vinculados.")
}

/** Órbita (Spanish) result after a confirmed delete. */
internal fun personalDeletedMessageEs(status: MobileMeetingStatus, deleted: Boolean): String = when {
    !deleted -> "No se pudo eliminar. Detén la grabación primero y revisa el espacio disponible."
    status == MobileMeetingStatus.DRAFT -> "Reunión eliminada de este teléfono."
    else -> "Grabación eliminada de este teléfono."
}

/** Confirmation text for deleting an interrupted or failed phone recording of an account meeting. */
internal fun accountDeleteMessage(queued: Boolean, uploaded: Boolean): String = buildString {
    append("This recording and its audio file will be removed from this phone. This cannot be undone.")
    if (queued) append(" Its pending upload is cancelled.")
    if (uploaded) append(" The copy uploaded to your account is not affected.")
}

/**
 * After a denied runtime permission: true when Android will not show its dialog again, so only the app's settings page
 * can grant it. Android reports that indirectly: the rationale flag is false after a denial although the app asked
 * before ([askedBefore]: a stored flag, or a rationale flag that was true before this request). A first request the user
 * merely dismissed also leaves the rationale false, which is why [askedBefore] is required.
 */
internal fun shouldOfferPermissionSettings(granted: Boolean, askedBefore: Boolean, rationaleAfterDenial: Boolean): Boolean =
    !granted && askedBefore && !rationaleAfterDenial

/**
 * Whether Imba-Context may already have requested a permission before this request, for [shouldOfferPermissionSettings].
 * Evidence is a stored [PermissionPrompts] flag, a rationale flag that was true before this request, or an install that
 * was updated from an earlier build ([firstInstallMillis] differs from [lastUpdateMillis]): earlier builds requested the
 * calendar without recording it, so a user who exhausted Android's dialog there would otherwise get only a generic
 * message on the first tap, although Android will no longer ask.
 *
 * Conservative by design: on an updated install, a first request the user merely dismisses (rationale false) is read
 * as "Android will not ask again" and offers the Settings path, which still grants the permission. A fresh install
 * keeps the strict rule.
 */
internal fun permissionMayHaveBeenAsked(storedFlag: Boolean, rationaleBeforeRequest: Boolean,
                                        firstInstallMillis: Long, lastUpdateMillis: Long): Boolean =
    storedFlag || rationaleBeforeRequest || firstInstallMillis != lastUpdateMillis

/**
 * Android 13+ hides a foreground service notification (and its Stop action) without POST_NOTIFICATIONS. Ask once
 * before recording; the answer never blocks recording, and a remembered request is not repeated.
 */
internal fun shouldRequestNotificationPermission(sdkInt: Int, granted: Boolean, askedBefore: Boolean): Boolean =
    sdkInt >= 33 && !granted && !askedBefore

/**
 * Android 12+ needs BLUETOOTH_CONNECT to route capture to a Bluetooth headset's microphone. Ask only when such a
 * headset is connected and the app has not asked before; a denial never blocks recording, which then uses the
 * phone's own microphone (the caller says so).
 */
internal fun shouldRequestBluetoothPermission(sdkInt: Int, granted: Boolean, askedBefore: Boolean,
                                              bluetoothHeadsetConnected: Boolean): Boolean =
    sdkInt >= 31 && bluetoothHeadsetConnected && !granted && !askedBefore

/** Which permissions to request before recording. All false: start immediately. */
internal data class RecordingPermissionPlan(val microphone: Boolean, val notifications: Boolean, val bluetooth: Boolean = false) {
    val needsRequest: Boolean get() = microphone || notifications || bluetooth
}

internal fun recordingPermissionPlan(sdkInt: Int, microphoneGranted: Boolean, notificationsGranted: Boolean,
                                     notificationsAskedBefore: Boolean, bluetoothGranted: Boolean = true,
                                     bluetoothAskedBefore: Boolean = false,
                                     bluetoothHeadsetConnected: Boolean = false) = RecordingPermissionPlan(
    microphone = !microphoneGranted,
    notifications = shouldRequestNotificationPermission(sdkInt, notificationsGranted, notificationsAskedBefore),
    bluetooth = shouldRequestBluetoothPermission(sdkInt, bluetoothGranted, bluetoothAskedBefore, bluetoothHeadsetConnected),
)

/** Whether a Bluetooth headset microphone is connected now. Listing devices needs no permission. */
internal fun Context.bluetoothHeadsetConnected(): Boolean = runCatching {
    getSystemService(android.media.AudioManager::class.java)
        ?.getDevices(android.media.AudioManager.GET_DEVICES_INPUTS).orEmpty()
        .any { it.type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO || it.type == android.media.AudioDeviceInfo.TYPE_BLE_HEADSET }
}.getOrDefault(false)

/** After a recording permission request: BLUETOOTH_CONNECT was part of it and is still not granted. */
internal fun Activity.bluetoothRefused(requested: Array<out String>): Boolean =
    Build.VERSION.SDK_INT >= 31 && Manifest.permission.BLUETOOTH_CONNECT in requested &&
        checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED

/** A Bluetooth headset is connected but this app may not use its microphone (Android 12+ without BLUETOOTH_CONNECT). */
internal fun Activity.bluetoothMicrophoneUnavailable(): Boolean =
    Build.VERSION.SDK_INT >= 31 &&
        checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED &&
        bluetoothHeadsetConnected()

/** Shown when BLUETOOTH_CONNECT was refused: recording goes on, with the phone's own microphone. */
internal const val BLUETOOTH_DENIED_COPY_ES =
    "Sin permiso de Bluetooth: se grabará con el micrófono del teléfono, no con el de tus audífonos."

/** Remembers which runtime permissions this app has requested, so prompts are not repeated or misread. */
internal class PermissionPrompts(context: Context) {
    private val prefs = context.getSharedPreferences("permission-prompts", Context.MODE_PRIVATE)
    fun asked(permission: String): Boolean = prefs.getBoolean(permission, false)
    fun markAsked(permission: String) { prefs.edit().putBoolean(permission, true).apply() }
}

/** Runtime permissions to request before recording; empty means start now. */
internal class RecordingPermissionRequest(val permissions: Array<String>, val microphoneAskedBefore: Boolean)

/** Plans the pre-recording request and remembers it, so notifications are asked once and a later denial can be read. */
internal fun Activity.prepareRecordingPermissions(): RecordingPermissionRequest {
    val prompts = PermissionPrompts(this)
    val granted = { permission: String -> checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED }
    val bluetoothGranted = Build.VERSION.SDK_INT < 31 || granted(Manifest.permission.BLUETOOTH_CONNECT)
    val plan = recordingPermissionPlan(Build.VERSION.SDK_INT, granted(Manifest.permission.RECORD_AUDIO),
        Build.VERSION.SDK_INT < 33 || granted(Manifest.permission.POST_NOTIFICATIONS),
        prompts.asked(Manifest.permission.POST_NOTIFICATIONS),
        bluetoothGranted = bluetoothGranted,
        bluetoothAskedBefore = Build.VERSION.SDK_INT >= 31 && prompts.asked(Manifest.permission.BLUETOOTH_CONNECT),
        bluetoothHeadsetConnected = !bluetoothGranted && bluetoothHeadsetConnected())
    val microphoneAskedBefore = plan.microphone && (prompts.asked(Manifest.permission.RECORD_AUDIO) ||
        shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO))
    val permissions = buildList {
        if (plan.microphone) add(Manifest.permission.RECORD_AUDIO)
        if (plan.notifications) add(Manifest.permission.POST_NOTIFICATIONS)
        if (plan.bluetooth && Build.VERSION.SDK_INT >= 31) add(Manifest.permission.BLUETOOTH_CONNECT)
    }
    permissions.forEach(prompts::markAsked)
    return RecordingPermissionRequest(permissions.toTypedArray(), microphoneAskedBefore)
}

/** After a denied request for [permission]: whether only the settings page can still grant it. */
internal fun Activity.permissionNeedsSettings(permission: String, askedBefore: Boolean): Boolean = shouldOfferPermissionSettings(
    granted = checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED,
    askedBefore = askedBefore,
    rationaleAfterDenial = shouldShowRequestPermissionRationale(permission),
)

/** After a request that included RECORD_AUDIO was denied: whether only the settings page can still grant it. */
internal fun Activity.microphoneNeedsSettings(askedBefore: Boolean): Boolean =
    permissionNeedsSettings(Manifest.permission.RECORD_AUDIO, askedBefore)

/** Wording of a permission settings dialog: English for the native screens, Spanish for Órbita. */
internal data class PermissionSettingsCopy(val title: String, val message: String, val dismiss: String, val open: String, val fallback: String) {
    companion object {
        val ENGLISH = PermissionSettingsCopy("Allow microphone access",
            "Android will not ask again for the microphone. To record with this phone, open Imba-Context’s settings, " +
                "tap Permissions › Microphone and choose “Allow only while using the app”.",
            "Not now", "Open settings", "Open Android Settings › Apps › Imba-Context to allow the microphone.")
        val SPANISH = PermissionSettingsCopy("Permite el acceso al micrófono",
            "Android ya no volverá a preguntar por el micrófono. Para grabar con este teléfono, abre los ajustes de Imba-Context, " +
                "toca Permisos › Micrófono y elige «Permitir solo mientras se usa la app».",
            "Ahora no", "Abrir ajustes", "Abre Ajustes de Android › Apps › Imba-Context para permitir el micrófono.")
        val SPEECH_SPANISH = PermissionSettingsCopy("Permiso para transcribir",
            "La grabación sigue guardada. Para transcribirla en este teléfono, permite Micrófono en los ajustes de Imba-Context y vuelve a tocar Reintentar. No se grabará audio nuevo.",
            "Ahora no", "Abrir ajustes", "Abre Ajustes de Android › Apps › Imba-Context para permitir el micrófono.")
        /** The same explanation for the calendar, so a blocked permission is never a silent no-op. */
        val CALENDAR_SPANISH = PermissionSettingsCopy("Permite el acceso al calendario",
            "Android ya no volverá a preguntar por el calendario. Para ver tu agenda aquí, abre los ajustes de Imba-Context, " +
                "toca Permisos › Calendario y elige «Permitir».",
            "Ahora no", "Abrir ajustes", "Abre Ajustes de Android › Apps › Imba-Context para permitir el calendario.")
    }
}

/** Explains how to allow a permission once Android will no longer ask, with a shortcut to this app's settings. */
internal fun Activity.showPermissionSettingsDialog(copy: PermissionSettingsCopy = PermissionSettingsCopy.ENGLISH) {
    if (isFinishing || isDestroyed) return
    AlertDialog.Builder(this).setTitle(copy.title)
        .setMessage(copy.message)
        .setNegativeButton(copy.dismiss, null)
        .setPositiveButton(copy.open) { _, _ -> openAppSettings(copy.fallback) }
        .show()
}

internal fun Activity.openAppSettings(fallback: String = PermissionSettingsCopy.ENGLISH.fallback) {
    runCatching {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
    }.onFailure { Toast.makeText(this, fallback, Toast.LENGTH_LONG).show() }
}
