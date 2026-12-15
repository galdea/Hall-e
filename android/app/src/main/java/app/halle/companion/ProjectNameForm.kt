package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.content.res.ColorStateList
import android.os.Handler
import android.os.Looper
import android.text.Editable
import android.text.InputFilter
import android.text.TextWatcher
import android.widget.CheckBox
import android.widget.LinearLayout
import android.widget.ScrollView
import org.json.JSONObject

/** Selecting suggestions does not send invitations. */
internal fun projectNameForm(
    activity: Activity, ui: OrbitaKit, existingName: String?, initialName: String,
    meetings: List<JSONObject>, selected: MutableSet<String>, canInvite: Boolean,
    isCurrent: () -> Boolean, save: (String, Set<String>) -> Unit,
    invite: (String, Set<String>) -> Unit,
    ownerEmail: String? = null,
    linkedEmails: Set<String> = emptySet(),
    gmailSearch: ((String, (List<GmailProjectSuggestions.Person>) -> Unit) -> Unit)? = null,
    gmailRememberedSearch: ((String, (List<GmailProjectSuggestions.Person>) -> Unit) -> Unit)? = null,
): AlertDialog.Builder {
    val name = ui.input("Por ejemplo, Estudio Sur", existingName ?: initialName)
    name.filters = arrayOf(InputFilter.LengthFilter(120))
    val fields = ui.fields(ui.field("Nombre del proyecto", name))
    var chosen: () -> Set<String> = { selected.toSet() }
    var updateButtons: () -> Unit = {}
    if (existingName == null) {
        fields.addView(ui.heading("¿Con quién trabajas?"))
        val search = ui.input("Buscar o escribir un correo")
        val rows = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        val excluded = linkedEmails + setOfNotNull(ownerEmail?.trim()?.lowercase(java.util.Locale.ROOT))
        val status = ui.muted("")
        var gmailPeople = emptyMap<String, Boolean>()
        var reviewed = false
        var typedExcluded = false
        var autoSelected = emptySet<String>()
        val handler = Handler(Looper.getMainLooper())
        var pendingSearch: Runnable? = null
        var generation = 0
        fun typedAddress() = ProjectSetupCandidates.address(search.text.toString())?.takeUnless { it in excluded || typedExcluded }
        chosen = { selected.toSet() + listOfNotNull(typedAddress()) }
        fun showCount() {
            updateButtons()
            status.text = when (val count = chosen().size) {
                0 -> "Marca a quienes quieras incluir."
                1 -> "1 persona seleccionada"
                else -> "$count personas seleccionadas"
            }
        }
        fun updateRows() {
            rows.removeAllViews()
            showCount()
            if (!isCurrent()) return
            val candidates = ProjectSetupCandidates.suggestions(meetings, name.text.toString(), search.text.toString(), excluded)
            val typed = ProjectSetupCandidates.address(search.text.toString())?.takeUnless { it in excluded }
            for (address in selected + candidates.map { it.address } + gmailPeople.keys + listOfNotNull(typed)) {
                val count = candidates.firstOrNull { it.address == address }?.meetings
                val reasons = listOfNotNull(count?.let { if (it == 1) "1 reunión" else "$it reuniones" },
                    when (gmailPeople[address]) { true -> "Envió correo"; false -> "Recibió correo"; null -> null })
                val label = if (reasons.isEmpty()) address else "$address · ${reasons.joinToString(" · ")}"
                rows.addView(CheckBox(activity).apply {
                    text = label
                    contentDescription = label
                    setTextColor(OrbitaColors.TEXT)
                    minHeight = ui.dp(48)
                    buttonTintList = ColorStateList(
                        arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
                        intArrayOf(OrbitaColors.ACCENT, OrbitaColors.MUTED),
                    )
                    isChecked = address in selected || (address == typed && !typedExcluded)
                    setOnCheckedChangeListener { _, checked ->
                        reviewed = true
                        autoSelected = emptySet()
                        if (address == typed) typedExcluded = !checked
                        if (checked) selected.add(address) else selected.remove(address)
                        showCount()
                    }
                })
            }
            if (candidates.isEmpty() && selected.isEmpty() && gmailPeople.isEmpty() && typed == null)
                rows.addView(ui.muted(if (name.text.isBlank()) "Escribe el nombre para encontrar personas." else "Sin coincidencias todavía."))
        }
        fun receive(requestedName: String, requestGeneration: Int, people: List<GmailProjectSuggestions.Person>) {
            if (!isCurrent() || requestedName != name.text.toString() || requestGeneration != generation) return
            gmailPeople = people.mapNotNull { person -> ProjectSetupCandidates.address(person.email)?.takeUnless { it in excluded }?.let { it to person.sender } }.toMap()
            if (!reviewed) {
                val meetingsByAddress = ProjectSetupCandidates.suggestions(meetings, requestedName, excluded = excluded).associateBy { it.address }
                val likely = gmailPeople.filter { (address, sender) -> sender && (meetingsByAddress[address]?.meetings ?: 0) >= 2 }.keys
                selected.removeAll(autoSelected)
                selected.addAll(likely)
                autoSelected = likely.toSet()
            }
            updateRows()
        }
        fun scheduleRemembered() {
            pendingSearch?.let(handler::removeCallbacks)
            val requestedName = name.text.toString()
            val requestGeneration = generation
            if (gmailRememberedSearch == null || requestedName.isBlank()) return
            val runnable = Runnable { if (isCurrent() && requestGeneration == generation) gmailRememberedSearch(requestedName) { receive(requestedName, requestGeneration, it) } }
            pendingSearch = runnable
            handler.postDelayed(runnable, 650)
        }
        name.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                generation++
                gmailPeople = emptyMap()
                selected.removeAll(autoSelected)
                autoSelected = emptySet()
                updateRows()
                scheduleRemembered()
            }
            override fun afterTextChanged(s: Editable?) = Unit
        })
        search.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) { reviewed = true; autoSelected = emptySet(); typedExcluded = false; updateRows() }
            override fun afterTextChanged(s: Editable?) = Unit
        })
        updateRows()
        fields.addView(ui.fields(search, status, rows))
        fields.addView(ui.button(OrbitaButton.TEXT, "Agregar otro correo") {
            typedAddress()?.let { selected.add(it); search.text.clear(); updateRows() }
                ?: run { search.error = "Escribe un correo válido." }
        })
        if (gmailSearch != null) {
            fields.addView(ui.button(OrbitaButton.SECONDARY, "Buscar en Gmail") {
                pendingSearch?.let(handler::removeCallbacks)
                val requestedName = name.text.toString()
                val requestGeneration = generation
                if (requestedName.isBlank()) name.error = "Escribe el nombre del proyecto."
                if (requestedName.isNotBlank() && isCurrent()) gmailSearch(requestedName) { receive(requestedName, requestGeneration, it) }
            })
        }
        scheduleRemembered()
    }
    val builder = OrbitaDialogBuilder(activity, ui)
    builder.whenShown = { dialog ->
        updateButtons = {
            val valid = runCatching { AccountProjectRegistry.validName(name.text.toString()) }.isSuccess
            dialog.getButton(AlertDialog.BUTTON_POSITIVE)?.isEnabled = valid
            dialog.getButton(AlertDialog.BUTTON_NEUTRAL)?.isEnabled = valid && chosen().size in 1..100
        }
        name.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = updateButtons()
            override fun afterTextChanged(s: Editable?) = Unit
        })
        updateButtons()
    }
    builder.setTitle(if (existingName == null) "¿Cómo se llama el proyecto?" else "Cambiar nombre")
        .setView(ScrollView(activity).apply { addView(fields) }).setNegativeButton("Cancelar", null)
        .setPositiveButton("Guardar") { _, _ -> if (isCurrent()) save(name.text.toString(), chosen()) }
    if (existingName == null && canInvite) {
        fields.addView(ui.muted("Guardar no invita a nadie. Si invitas, verán lo compartido desde que se unan."))
        builder.setNeutralButton("Crear e invitar") { _, _ -> if (isCurrent()) invite(name.text.toString(), chosen()) }
    }
    return builder
}
