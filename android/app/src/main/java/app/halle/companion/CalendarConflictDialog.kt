package app.halle.companion

import android.app.AlertDialog

/** The warning deliberately exposes no event details from linked calendars. */
internal fun calendarConflictDialog(builder: AlertDialog.Builder, accept: () -> Unit): AlertDialog.Builder =
    builder.setTitle("Horario ocupado")
        .setMessage("Una actividad en tus calendarios conectados ocupa este horario. ¿Quieres reservarlo de todos modos?")
        .setNegativeButton("Revisar horario", null)
        .setPositiveButton("Reservar de todos modos") { _, _ -> accept() }
