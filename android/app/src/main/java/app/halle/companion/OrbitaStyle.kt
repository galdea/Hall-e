package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.InsetDrawable
import android.graphics.drawable.LayerDrawable
import android.graphics.drawable.StateListDrawable
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowInsetsController
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/**
 * Grafito palette, shared by the native account screens. Same tokens as the WebView
 * (android/mobile-ui/src/app.css) and docs/design/grafito/GRAFITO.md: one warm grey family, depth by
 * tone instead of borders, paper for the primary action, blue only for focus, red only for recording
 * and danger. The keys are the ones the screens already call, so no screen changes:
 *
 *   BG   fondo #33353a · PANEL superficie 1 #43464d (card, sheet, dialog) · CONTROL superficie 2
 *   MINT/MINT_PRESSED/ON_MINT  papel #f6f4f0 and its ink #1d1a17 — the primary action, not a hue
 *   ACCENT  acento IMBA #60a5fa — focus, caret, selection; never running text (3.72:1 on PANEL)
 *   RED     #ff4d4d, the record dot only; RECORDING/DANGER_TEXT are the same red at text weight
 *
 * Depth is tone, so a filled control may never share its parent's tone. The screens put the same
 * button and field both straight on the page (BG) and inside a card or dialog (PANEL), so a filled
 * control rests on CONTROL, one step above either, and a field recesses to BG the way the prototype
 * does on a sheet (`.sheet input{background:var(--bg)}`). DANGER keeps its own fill because
 * DANGER_TEXT only reaches 3.75:1 on CONTROL.
 */
internal class OrbitaPalette(
    val night: Boolean,
    val BG: Int, val PANEL: Int, val LINE: Int, val TEXT: Int, val MUTED: Int,
    val MINT: Int, val MINT_PRESSED: Int, val ON_MINT: Int, val ACCENT: Int,
    val CONTROL: Int, val CONTROL_PRESSED: Int, val PRESSED: Int, val MESSAGE: Int,
    val DANGER_BG: Int, val DANGER_PRESSED: Int, val DANGER_TEXT: Int, val ERROR_BG: Int,
    val RED: Int, val RECORDING: Int,
)

/**
 * The native screens follow Android's dark mode like the WebView does: Grafito oscuro is the `:root` block
 * of app.css, Grafito claro its `@media (prefers-color-scheme:light)` block. [adopt] picks one from the
 * Activity's configuration before any view is built; a mode change recreates the Activity, which adopts again.
 */
internal object OrbitaColors {
    val DARK = OrbitaPalette(
        night = true,
        BG = 0xFF33353A.toInt(), PANEL = 0xFF43464D.toInt(),
        /** Was a 1dp rule; in Grafito it is the raised tone itself, so those strokes disappear. */
        LINE = 0xFF43464D.toInt(),
        TEXT = 0xFFEEF0F3.toInt(), MUTED = 0xFFC3C7CE.toInt(),
        MINT = 0xFFF6F4F0.toInt(), MINT_PRESSED = 0xFFE8E4DC.toInt(), ON_MINT = 0xFF1D1A17.toInt(),
        ACCENT = 0xFF60A5FA.toInt(),
        /** Superficie 2: a filled control at rest, above both the page and a card. */
        CONTROL = 0xFF50545C.toInt(),
        /** The high tone of the background gradient: pressed, and darker than every parent tone. */
        CONTROL_PRESSED = 0xFF3B3E44.toInt(),
        PRESSED = 0xFF50545C.toInt(), MESSAGE = 0xFF50545C.toInt(),
        /** Danger rests recessed: DANGER_TEXT is 6.05:1 here and only 3.75:1 on CONTROL. */
        DANGER_BG = 0xFF33353A.toInt(), DANGER_PRESSED = 0xFF3B3E44.toInt(), DANGER_TEXT = 0xFFFF9B92.toInt(),
        /** The quiet danger button's pressed wash; differs from the page and from a card. */
        ERROR_BG = 0xFF3B3E44.toInt(),
        RED = 0xFFFF4D4D.toInt(), RECORDING = 0xFFFF9B92.toInt(),
    )

    /** Grafito claro: light warm grey page (never white), lighter cards, graphite paper, deeper accent and red. */
    val LIGHT = OrbitaPalette(
        night = false,
        BG = 0xFFE4E3DF.toInt(), PANEL = 0xFFF3F2EF.toInt(), LINE = 0xFFF3F2EF.toInt(),
        TEXT = 0xFF1D1F23.toInt(), MUTED = 0xFF42464D.toInt(),
        MINT = 0xFF2B2D32.toInt(), MINT_PRESSED = 0xFF3B3E44.toInt(), ON_MINT = 0xFFF6F4F0.toInt(),
        ACCENT = 0xFF1D57B0.toInt(),
        CONTROL = 0xFFD5D3CE.toInt(), CONTROL_PRESSED = 0xFFC8C6C0.toInt(),
        PRESSED = 0xFFD5D3CE.toInt(), MESSAGE = 0xFFD5D3CE.toInt(),
        DANGER_BG = 0xFFE4E3DF.toInt(), DANGER_PRESSED = 0xFFECEAE6.toInt(), DANGER_TEXT = 0xFFA3241C.toInt(),
        ERROR_BG = 0xFFECEAE6.toInt(),
        RED = 0xFFD42A2A.toInt(), RECORDING = 0xFFA3241C.toInt(),
    )

    @Volatile var palette: OrbitaPalette = DARK
        private set

    /** Choose the palette for [context]'s current night mode. Call before building any view. */
    fun adopt(context: Context): OrbitaPalette {
        val mask = context.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK
        palette = if (mask == android.content.res.Configuration.UI_MODE_NIGHT_YES) DARK else LIGHT
        return palette
    }

    internal fun use(value: OrbitaPalette) { palette = value }

    val night get() = palette.night
    val BG get() = palette.BG
    val PANEL get() = palette.PANEL
    val LINE get() = palette.LINE
    val TEXT get() = palette.TEXT
    val MUTED get() = palette.MUTED
    val MINT get() = palette.MINT
    val MINT_PRESSED get() = palette.MINT_PRESSED
    val ON_MINT get() = palette.ON_MINT
    val ACCENT get() = palette.ACCENT
    val CONTROL get() = palette.CONTROL
    val CONTROL_PRESSED get() = palette.CONTROL_PRESSED
    val PRESSED get() = palette.PRESSED
    val MESSAGE get() = palette.MESSAGE
    val DANGER_BG get() = palette.DANGER_BG
    val DANGER_PRESSED get() = palette.DANGER_PRESSED
    val DANGER_TEXT get() = palette.DANGER_TEXT
    val ERROR_BG get() = palette.ERROR_BG
    val RED get() = palette.RED
    val RECORDING get() = palette.RECORDING
}

/** WCAG relative luminance of an opaque ARGB colour. */
internal fun relativeLuminance(argb: Int): Double {
    fun channel(shift: Int): Double {
        val c = ((argb shr shift) and 0xFF) / 255.0
        return if (c <= 0.04045) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
}

/** WCAG contrast ratio between two opaque colours (1..21). */
internal fun contrastRatio(foreground: Int, background: Int): Double {
    val a = relativeLuminance(foreground); val b = relativeLuminance(background)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

/** Spanish (es-CL) copy for the private agenda that depends on data. Static strings live with the screens. */
internal object AgendaCopy {
    val locale: Locale = Locale.forLanguageTag("es-CL")
    private val clock = DateTimeFormatter.ofPattern("HH:mm")
    private val shortDate = DateTimeFormatter.ofPattern("dd/MM")

    fun phoneStatus(status: MobileMeetingStatus): String = when (status) {
        MobileMeetingStatus.DRAFT -> "Borrador"
        MobileMeetingStatus.STARTING -> "Iniciando"
        MobileMeetingStatus.RECORDING -> "Grabando"
        MobileMeetingStatus.PAUSED -> "En pausa · otra app usa el micrófono"
        MobileMeetingStatus.RECORDED -> "Grabada"
        MobileMeetingStatus.INTERRUPTED -> "Interrumpida"
        MobileMeetingStatus.FAILED -> "Falló"
    }

    /** Account recording states from the service; an unknown state is shown as sent. */
    fun recordingStatus(raw: String): String = when (raw) {
        "uploading" -> "Subiendo"
        "stored" -> "Guardada en tu cuenta"
        "queued" -> "En cola"
        "submitting" -> "Enviando al servicio"
        "processing" -> "Transcribiendo"
        "review" -> "Necesita revisión"
        "failed" -> "Falló"
        "completed" -> "Transcrita"
        "disposing" -> "Eliminando"
        else -> raw
    }

    /** Friendly Spanish copy for coordinator recording detail codes; falls back to raw if unknown. */
    fun recordingDetail(detail: String?): String? = when (detail?.trim()?.ifEmpty { null }) {
        null -> null
        "provider_credentials" -> "Reintento pendiente por credenciales del servicio"
        "provider_busy" -> "Servicio ocupado · reintentando"
        "provider_unconfigured" -> "Servicio de transcripción pendiente de configuración"
        "submission_uncertain" -> "Envío sin confirmación · puedes reintentar"
        "provider_rejected" -> "El servicio rechazó el audio · puedes reintentar"
        else -> detail.trim()
    }

    fun providerName(id: String): String = when (id) {
        ON_DEVICE_TRANSCRIPTION -> "En este teléfono"
        PRIVATE_AUDIO -> "Imba Context · audio privado"
        "elevenlabs" -> "ElevenLabs Scribe v2"
        "deepgram" -> "Deepgram"
        "speechmatics" -> "Speechmatics · UE"
        else -> id
    }

    /** State line of a phone recording under an account meeting; [queue] is its upload queue entry, if any. */
    fun phoneRecordingLine(
        status: MobileMeetingStatus,
        queue: JSONObject?,
        staging: Boolean,
        uploaded: Boolean,
        audioAutoDeleted: Boolean = false,
    ): String {
        if (audioAutoDeleted) return AUDIO_AUTO_DELETED_COPY_ES
        return phoneStatus(status) + " · " + when {
            queue?.optString("problemReason") == "provider_not_allowed" ->
                "el proveedor no está permitido en tu cuenta (puedes reintentar)"
            queue?.opt("problem") is Number -> "la subida necesita atención (HTTP ${queue.getInt("problem")})"
            queue?.has("problem") == true -> "comprueba que el archivo de audio siga en este teléfono"
            queue != null && staging -> "en cola para staging"
            queue != null -> "en cola para " + providerName(queue.getString("provider"))
            uploaded -> "subida a tu cuenta"
            else -> "solo en este teléfono"
        }
    }

    /** Confirmation for deleting an interrupted or failed phone recording of an account meeting. */
    fun deletePhoneCopyMessage(queued: Boolean, uploaded: Boolean): String = buildString {
        append("Esta grabación y su archivo de audio se borran de este teléfono. No se puede deshacer.")
        if (queued) append(" Su subida pendiente se cancela.")
        if (uploaded) append(" La copia que ya subiste a tu cuenta no cambia.")
    }

    /** "viernes 27 de noviembre", with the year only when it is not [today]'s. */
    fun dayLabel(date: LocalDate, today: LocalDate): String = date.format(DateTimeFormatter.ofPattern(
        if (date.year == today.year) "EEEE d 'de' MMMM" else "EEEE d 'de' MMMM 'de' yyyy", locale))

    /** "10:00 – 10:30" on one day; otherwise each end carries its date. */
    fun timeRange(start: ZonedDateTime, end: ZonedDateTime): String =
        if (start.toLocalDate() == end.toLocalDate()) start.format(clock) + " – " + end.format(clock)
        else start.format(shortDate) + " " + start.format(clock) + " – " + end.format(shortDate) + " " + end.format(clock) +
            (if (start.year != end.year) " (${end.year})" else "")

    fun rowDate(start: ZonedDateTime): String = start.format(shortDate)
    fun rowTime(start: ZonedDateTime): String = start.format(clock)
    fun syncedAt(time: LocalTime): String = "Sincronizado a las " + time.withNano(0)
}

internal enum class OrbitaButton { PRIMARY, SECONDARY, TEXT, DANGER, DANGER_QUIET }

/** Builds Orbita-styled native views. Sizes are dp, text sizes sp, so system font scale applies. */
internal class OrbitaKit(private val context: Context) {
    private val metrics = context.resources.displayMetrics
    val regular: Typeface = Typeface.create(Typeface.SANS_SERIF, 400, false)
    val medium: Typeface = Typeface.create(Typeface.SANS_SERIF, 500, false)
    val mono: Typeface = Typeface.MONOSPACE

    fun dp(value: Number): Int = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), metrics).roundToInt()
    private fun sp(value: Float): Int = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, value, metrics).roundToInt()

    fun rounded(fill: Int, radiusDp: Number, stroke: Int? = null, strokeDp: Number = 1): GradientDrawable = GradientDrawable().apply {
        setColor(fill); cornerRadius = dp(radiusDp).toFloat()
        if (stroke != null) setStroke(max(1, dp(strokeDp)), stroke)
    }

    private fun states(normal: Drawable, pressed: Drawable, focused: Drawable) = StateListDrawable().apply {
        addState(intArrayOf(android.R.attr.state_pressed), pressed)
        addState(intArrayOf(android.R.attr.state_focused), focused)
        addState(intArrayOf(), normal)
    }

    private fun colors(color: Int) = ColorStateList(arrayOf(intArrayOf(-android.R.attr.state_enabled), intArrayOf()),
        intArrayOf(Color.argb(122, Color.red(color), Color.green(color), Color.blue(color)), color))

    fun params(width: Int = LinearLayout.LayoutParams.MATCH_PARENT, top: Int = 0, bottom: Int = 0) =
        LinearLayout.LayoutParams(width, LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(top); bottomMargin = dp(bottom) }

    fun text(value: CharSequence, sizeSp: Float = 16f, color: Int = OrbitaColors.TEXT, face: Typeface = regular,
             lineSp: Float = sizeSp * 1.5f): TextView = TextView(context).apply {
        text = value
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        setTextColor(color); typeface = face
        lineHeight = sp(lineSp)
        layoutParams = params()
    }

    /** h1: 34sp, weight 500, letter-spacing −1.2px. */
    fun title(value: CharSequence, sizeSp: Float = 34f) = text(value, sizeSp, face = medium, lineSp = sizeSp * 1.16f).apply {
        letterSpacing = -1.2f / 34f; isAccessibilityHeading = true; layoutParams = params(bottom = 12)
    }

    fun heading(value: CharSequence) = text(value, 18f, face = medium, lineSp = 26f).apply {
        isAccessibilityHeading = true; layoutParams = params(top = 28, bottom = 4)
    }

    /**
     * Small section label above a group. Plain sentence case: Grafito drops the uppercase monospace
     * tag (LLM_UI_SMELLS §1), which also lets a day label read as a day and not as a serial number.
     */
    fun eyebrow(value: CharSequence) = text(value, 12.5f, OrbitaColors.MUTED, regular, 18f).apply {
        layoutParams = params(top = 10, bottom = 12)
    }

    fun body(value: CharSequence, sizeSp: Float = 16f) = text(value, sizeSp).apply { layoutParams = params(top = 8, bottom = 8) }
    fun muted(value: CharSequence, sizeSp: Float = 14f) = text(value, sizeSp, OrbitaColors.MUTED).apply { layoutParams = params(top = 4, bottom = 4) }
    fun status(value: CharSequence, color: Int = OrbitaColors.MINT) = text(value, 13f, color, lineSp = 20f).apply {
        layoutParams = params(top = 4, bottom = 4)
    }

    /** Notice band: light text on surface 2, no colour. Polite live region, so TalkBack reads changes. */
    fun message(value: CharSequence) = text(value, 13f, lineSp = 20f).apply {
        background = rounded(OrbitaColors.MESSAGE, 16)
        setPadding(dp(14), dp(10), dp(14), dp(10))
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        layoutParams = params(top = 4, bottom = 8)
    }

    fun button(kind: OrbitaButton, label: CharSequence, description: CharSequence? = null, onClick: () -> Unit): Button =
        Button(context).apply {
            text = label; isAllCaps = false; stateListAnimator = null
            typeface = medium
            val (fill, pressed, ink) = when (kind) {
                OrbitaButton.PRIMARY -> listOf(OrbitaColors.MINT, OrbitaColors.MINT_PRESSED, OrbitaColors.ON_MINT)
                OrbitaButton.SECONDARY -> listOf(OrbitaColors.CONTROL, OrbitaColors.CONTROL_PRESSED, OrbitaColors.TEXT)
                OrbitaButton.TEXT -> listOf(Color.TRANSPARENT, OrbitaColors.PRESSED, OrbitaColors.MINT)
                OrbitaButton.DANGER -> listOf(OrbitaColors.DANGER_BG, OrbitaColors.DANGER_PRESSED, OrbitaColors.DANGER_TEXT)
                OrbitaButton.DANGER_QUIET -> listOf(Color.TRANSPARENT, OrbitaColors.ERROR_BG, OrbitaColors.DANGER_TEXT)
            }
            val textButton = kind == OrbitaButton.TEXT
            // Grafito: actions are pills, so the radius is half the minimum height.
            val radius = if (textButton) 24 else 27
            // The stroke is drawn inside the shape, so the ring has to contrast with the control's own
            // fill, not with the page: the accent reaches only 2.31:1 on paper and 2.99:1 on CONTROL,
            // so those two filled kinds ring in their own ink and the rest take the accent.
            val ring = when (kind) {
                OrbitaButton.PRIMARY -> OrbitaColors.ON_MINT
                OrbitaButton.SECONDARY -> OrbitaColors.TEXT
                else -> OrbitaColors.ACCENT
            }
            background = states(rounded(fill, radius), rounded(pressed, radius), rounded(fill, radius, ring, 2))
            setTextColor(colors(ink))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, if (textButton) 14f else 16f)
            minWidth = dp(48); minimumWidth = dp(48)
            minHeight = dp(if (textButton) 48 else 54); minimumHeight = minHeight
            gravity = if (textButton) Gravity.START or Gravity.CENTER_VERTICAL else Gravity.CENTER
            setPadding(dp(if (textButton) 4 else 16), dp(10), dp(if (textButton) 4 else 16), dp(10))
            if (description != null) contentDescription = description
            layoutParams = if (textButton) params(LinearLayout.LayoutParams.WRAP_CONTENT, top = 2) else params(top = 14)
            setOnClickListener { onClick() }
        }

    /** Card: the raised tone, 28dp radius, no border. */
    fun card(): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        background = rounded(OrbitaColors.PANEL, 28)
        setPadding(dp(18), dp(14), dp(18), dp(18))
        layoutParams = params(top = 14, bottom = 4)
    }

    private fun divided(fill: Int): Drawable = LayerDrawable(arrayOf(ColorDrawable(OrbitaColors.LINE), ColorDrawable(fill))).apply {
        setLayerInset(1, 0, 0, 0, max(1, dp(1)))
    }

    /** Meeting row: time column, title/project/status, chevron; tonal rule below; announced as one button. */
    fun row(date: String, time: String, title: String, project: String, status: String?, description: String,
            onClick: () -> Unit): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        // Pressed lifts the row to the raised tone; surface 2 would drop muted text to 4.48:1.
        background = states(divided(OrbitaColors.BG), divided(OrbitaColors.PANEL), divided(OrbitaColors.PANEL))
        setPadding(0, dp(18), 0, dp(18))
        minimumHeight = dp(48)
        isClickable = true; isFocusable = true
        contentDescription = description
        accessibilityDelegate = object : View.AccessibilityDelegate() {
            override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(host, info); info.className = Button::class.java.name
            }
        }
        val clock = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            addView(text(time, 12f, OrbitaColors.TEXT, mono, 19f))
            addView(text(date, 12f, OrbitaColors.MUTED, mono, 19f))
            layoutParams = LinearLayout.LayoutParams(dp(56), LinearLayout.LayoutParams.WRAP_CONTENT).apply { marginEnd = dp(10) }
        }
        val main = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            addView(text(title, 16f, face = medium, lineSp = 22f))
            addView(text(project, 12f, OrbitaColors.MUTED, lineSp = 18f).apply { layoutParams = params(top = 4) })
            if (status != null) addView(text(status, 11f, OrbitaColors.MINT, lineSp = 17f).apply { layoutParams = params(top = 3) })
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val chevron = text("›", 22f, OrbitaColors.MUTED, lineSp = 26f).apply {
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            gravity = Gravity.END
            layoutParams = LinearLayout.LayoutParams(dp(28), LinearLayout.LayoutParams.WRAP_CONTENT)
        }
        addView(clock); addView(main); addView(chevron)
        layoutParams = params()
        setOnClickListener { onClick() }
    }

    /**
     * Field: recessed to the background tone, 14dp radius, 52dp minimum height; the accent appears
     * only on focus. Every field the screens build goes into a dialog, which is the raised tone, so
     * it recesses the way the prototype does on a sheet (`.sheet input{background:var(--bg)}`);
     * filling it with the raised tone would make it vanish into that surface.
     */
    fun input(hintText: String, value: String = ""): EditText = EditText(context).apply {
        id = View.generateViewId()
        hint = hintText; setSingleLine(); setText(value)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f); typeface = regular
        setTextColor(OrbitaColors.TEXT); setHintTextColor(OrbitaColors.MUTED)
        highlightColor = 0x5560A5FA
        textCursorDrawable = GradientDrawable().apply { setColor(OrbitaColors.ACCENT); setSize(dp(2), 0) }
        background = StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_focused), rounded(OrbitaColors.BG, 14, OrbitaColors.ACCENT, 2))
            addState(intArrayOf(), rounded(OrbitaColors.BG, 14))
        }
        setPadding(dp(13), dp(13), dp(13), dp(13))
        minHeight = dp(52); minimumHeight = minHeight
        layoutParams = params(top = 8)
    }

    /** Labelled field ("Proyecto" above its input), as in Orbita's `.field`. */
    fun field(label: String, input: View): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        addView(text(label, 13f, OrbitaColors.MUTED, lineSp = 19f).apply { labelFor = input.id })
        addView(input)
        layoutParams = params(top = 16)
    }

    /** Dialog body holding fields, padded like Orbita's dialog. */
    fun fields(vararg views: View): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(24), 0, dp(24), dp(8))
        views.forEach(::addView)
    }

    fun dialogTitle(value: CharSequence?): TextView = text(value ?: "", 22f, face = medium, lineSp = 28f).apply {
        isAccessibilityHeading = true
        setPadding(dp(24), dp(24), dp(24), dp(10))
    }

    /**
     * The IMBA mark in the top bar, from the same geometry as the launcher icon
     * (android/mobile-ui/src/brand-mark.mjs). It replaces the glowing green lens of the old robot:
     * decorative, so it stays out of the accessibility tree. The call site keeps its name.
     */
    fun chestLens(): View = ImageView(context).apply {
        setImageResource(R.drawable.ic_imba_mark)
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        layoutParams = LinearLayout.LayoutParams(dp(36), dp(36)).apply { marginEnd = dp(6) }
    }

    /** Dialog surface: the raised tone, 28dp radius, no border; paper (or danger) positive button. */
    fun styleDialog(dialog: AlertDialog, danger: Boolean = false) {
        dialog.window?.setBackgroundDrawable(InsetDrawable(rounded(OrbitaColors.PANEL, 28), dp(16)))
        dialog.findViewById<TextView>(android.R.id.message)?.apply {
            setTextColor(OrbitaColors.MUTED); setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f); lineHeight = sp(21f)
        }
        for ((which, ink) in listOf(AlertDialog.BUTTON_POSITIVE to if (danger) OrbitaColors.DANGER_TEXT else OrbitaColors.MINT,
            AlertDialog.BUTTON_NEGATIVE to OrbitaColors.TEXT, AlertDialog.BUTTON_NEUTRAL to OrbitaColors.TEXT)) {
            dialog.getButton(which)?.apply {
                isAllCaps = false; typeface = medium; setTextColor(colors(ink))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f); minHeight = dp(48); minimumHeight = dp(48)
                ellipsize = TextUtils.TruncateAt.END
            }
        }
    }
}

/** An AlertDialog builder whose dialogs carry Orbita's surface, title and buttons. */
internal class OrbitaDialogBuilder(context: Context, private val kit: OrbitaKit, private val danger: Boolean = false) :
    AlertDialog.Builder(context, if (OrbitaColors.night) android.R.style.Theme_Material_Dialog_Alert else android.R.style.Theme_Material_Light_Dialog_Alert) {
    var whenShown: ((AlertDialog) -> Unit)? = null
    override fun setTitle(title: CharSequence?): AlertDialog.Builder = setCustomTitle(kit.dialogTitle(title))
    override fun create(): AlertDialog = super.create().also { dialog ->
        dialog.window?.setBackgroundDrawable(InsetDrawable(kit.rounded(OrbitaColors.PANEL, 28), kit.dp(16)))
        dialog.setOnShowListener { kit.styleDialog(dialog, danger); whenShown?.invoke(dialog) }
    }
}

/** Edge-to-edge Grafito window; system-bar icons are dark on Grafito claro and light on Grafito oscuro. */
@Suppress("DEPRECATION")
internal fun Activity.applyOrbitaWindow() {
    window.setDecorFitsSystemWindows(false)
    window.statusBarColor = Color.TRANSPARENT
    window.navigationBarColor = Color.TRANSPARENT
    window.isStatusBarContrastEnforced = false
    window.isNavigationBarContrastEnforced = false
    window.setBackgroundDrawable(ColorDrawable(OrbitaColors.BG))
    val lightBars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
    window.insetsController?.setSystemBarsAppearance(if (OrbitaColors.night) 0 else lightBars, lightBars)
}
