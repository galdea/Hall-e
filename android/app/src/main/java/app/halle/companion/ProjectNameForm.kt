package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.content.res.ColorStateList
import android.text.Editable
import android.text.InputFilter
import android.text.TextWatcher
import android.widget.CheckBox
import android.widget.LinearLayout
import android.widget.ScrollView
import org.json.JSONObject

/** Shared native first-save form. Selecting suggestions has no network side effects. */
internal fun projectNameForm(
    activity: Activity, ui: OrbitaKit, existingName: String?, initialName: String,
    meetings: List<JSONObject>, selected: MutableSet<String>, canInvite: Boolean,
    isCurrent: () -> Boolean, save: (String, Set<String>) -> Unit,
    invite: (String, Set<String>) -> Unit,
): AlertDialog.Builder {
    val name = ui.input("Nombre del proyecto", existingName ?: initialName)
    name.filters = arrayOf(InputFilter.LengthFilter(120))
    val fields = ui.fields(ui.field("Nombre del proyecto", name))
    if (existingName == null) {
        fields.addView(ui.muted("Personas sugeridas a partir de las reuniones guardadas en esta cuenta. Solo se guardan las que marques."))
        val search = ui.input("Buscar por correo o reunión")
        val rows = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        fun updateRows() {
            rows.removeAllViews()
            if (!isCurrent()) return
            val candidates = ProjectSetupCandidates.people(meetings, name.text.toString(), search.text.toString())
            for (address in selected + candidates.take(5)) {
                rows.addView(CheckBox(activity).apply {
                    text = address
                    setTextColor(OrbitaColors.TEXT)
                    minHeight = ui.dp(48)
                    buttonTintList = ColorStateList(
                        arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
                        intArrayOf(OrbitaColors.ACCENT, OrbitaColors.MUTED),
                    )
                    isChecked = address in selected
                    setOnCheckedChangeListener { _, checked -> if (checked) selected.add(address) else selected.remove(address) }
                })
            }
            if (search.text.isNotBlank() && candidates.isEmpty()) rows.addView(ui.muted("Sin coincidencias."))
        }
        val watcher = object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = updateRows()
            override fun afterTextChanged(s: Editable?) = Unit
        }
        name.addTextChangedListener(watcher)
        search.addTextChangedListener(watcher)
        updateRows()
        fields.addView(ui.fields(ui.field("Personas", search), rows))
    }
    val builder = OrbitaDialogBuilder(activity, ui)
        .setTitle(if (existingName == null) "Nuevo proyecto de la cuenta" else "Cambiar nombre")
        .setView(ScrollView(activity).apply { addView(fields) }).setNegativeButton("Cancelar", null)
        .setPositiveButton("Guardar") { _, _ -> if (isCurrent()) save(name.text.toString(), selected.toSet()) }
    if (existingName == null && canInvite) {
        fields.addView(ui.muted("Crear e invitar enviará invitaciones solo a las personas marcadas como miembros, con acceso desde su incorporación."))
        builder.setNeutralButton("Crear e invitar") { _, _ -> if (isCurrent()) invite(name.text.toString(), selected.toSet()) }
    }
    return builder
}
