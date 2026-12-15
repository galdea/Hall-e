package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZonedDateTime

class OrbitaStyleTest {
    private val zone = ZoneId.of("America/Santiago")
    // OrbitaColors is process-wide and an Activity test may have adopted Grafito claro: these checks are the dark set.
    @Before fun darkPalette() = OrbitaColors.use(OrbitaColors.DARK)

    private fun at(date: String, time: String) = ZonedDateTime.of(LocalDate.parse(date), LocalTime.parse(time), zone)

    @Test fun contrastRatioMatchesWcagReferenceValues() {
        assertEquals(21.0, contrastRatio(0xFF000000.toInt(), 0xFFFFFFFF.toInt()), 0.01)
        assertEquals(1.0, contrastRatio(OrbitaColors.BG, OrbitaColors.BG), 0.0001)
        assertEquals(contrastRatio(OrbitaColors.MUTED, OrbitaColors.BG), contrastRatio(OrbitaColors.BG, OrbitaColors.MUTED), 0.0001)
    }

    @Test fun everyTextPairingMeetsAaForNormalText() {
        val pairs = mapOf(
            "text on bg" to (OrbitaColors.TEXT to OrbitaColors.BG),
            "text on panel" to (OrbitaColors.TEXT to OrbitaColors.PANEL),
            "text on message band" to (OrbitaColors.TEXT to OrbitaColors.MESSAGE),
            "text on pressed" to (OrbitaColors.TEXT to OrbitaColors.PRESSED),
            "muted on bg" to (OrbitaColors.MUTED to OrbitaColors.BG),
            "muted on panel" to (OrbitaColors.MUTED to OrbitaColors.PANEL),
            "mint on bg" to (OrbitaColors.MINT to OrbitaColors.BG),
            "mint on panel" to (OrbitaColors.MINT to OrbitaColors.PANEL),
            // Text buttons sit on the background and go to surface 2 while pressed.
            "mint on pressed" to (OrbitaColors.MINT to OrbitaColors.PRESSED),
            "on-mint on mint" to (OrbitaColors.ON_MINT to OrbitaColors.MINT),
            "on-mint on pressed mint" to (OrbitaColors.ON_MINT to OrbitaColors.MINT_PRESSED),
            "danger on danger bg" to (OrbitaColors.DANGER_TEXT to OrbitaColors.DANGER_BG),
            "danger on pressed danger bg" to (OrbitaColors.DANGER_TEXT to OrbitaColors.DANGER_PRESSED),
            "danger on error bg" to (OrbitaColors.DANGER_TEXT to OrbitaColors.ERROR_BG),
            "danger on bg" to (OrbitaColors.DANGER_TEXT to OrbitaColors.BG),
            "danger on panel" to (OrbitaColors.DANGER_TEXT to OrbitaColors.PANEL),
            "recording on bg" to (OrbitaColors.RECORDING to OrbitaColors.BG),
            "recording on panel" to (OrbitaColors.RECORDING to OrbitaColors.PANEL),
            // A pressed meeting row lifts to the raised tone and keeps its muted date and project line.
            "muted on a pressed row" to (OrbitaColors.MUTED to OrbitaColors.PANEL),
            "text on a pressed row" to (OrbitaColors.TEXT to OrbitaColors.PANEL),
            // The secondary button rests on surface 2 so it reads both on the page and inside a card.
            "secondary label" to (OrbitaColors.TEXT to OrbitaColors.CONTROL),
            "secondary label while pressed" to (OrbitaColors.TEXT to OrbitaColors.CONTROL_PRESSED),
            // A field recesses to the background tone inside its dialog.
            "what is typed in a field" to (OrbitaColors.TEXT to OrbitaColors.BG),
            "a field's hint" to (OrbitaColors.MUTED to OrbitaColors.BG),
        )
        for ((name, pair) in pairs) {
            val ratio = contrastRatio(pair.first, pair.second)
            assertTrue("$name is $ratio:1", ratio >= 4.5)
        }
    }

    /** The accent and the record dot never carry running text, so WCAG 1.4.11's 3:1 applies. */
    @Test fun accentAndRecordDotMeetTheNonTextThreshold() {
        val pairs = mapOf(
            "focus ring and caret on bg" to (OrbitaColors.ACCENT to OrbitaColors.BG),
            "focus ring and caret on panel" to (OrbitaColors.ACCENT to OrbitaColors.PANEL),
            // A GradientDrawable stroke is drawn inside the shape, so the primary button's ring sits on
            // paper; the accent only reaches 2.31:1 there, and the button's own ink is used instead.
            "focus ring on paper" to (OrbitaColors.ON_MINT to OrbitaColors.MINT),
            // Same reason on the secondary button: the accent is 2.99:1 on surface 2, so its ring is
            // the label's own tone.
            "focus ring on a secondary button" to (OrbitaColors.TEXT to OrbitaColors.CONTROL),
            // The quiet kinds are transparent, so their ring lands on whatever is behind them.
            "focus ring on a recessed field or danger button" to (OrbitaColors.ACCENT to OrbitaColors.BG),
            "record dot on bg" to (OrbitaColors.RED to OrbitaColors.BG),
        )
        for ((name, pair) in pairs) {
            val ratio = contrastRatio(pair.first, pair.second)
            assertTrue("$name is $ratio:1", ratio >= 3.0)
        }
        // Why the secondary button rings in its label tone rather than the accent.
        assertTrue(contrastRatio(OrbitaColors.ACCENT, OrbitaColors.CONTROL) < 3.0)
        // The accent clears 4.5:1 on the background but not on the raised tone, and the screens put
        // status text on both, so it is never used as text.
        assertTrue(contrastRatio(OrbitaColors.ACCENT, OrbitaColors.PANEL) < 4.5)
    }

    /**
     * Grafito separates a control from what it sits on by tone alone, so a filled control may never
     * share a tone with either parent the screens use: the page (BG) or a card, sheet or dialog
     * (PANEL). Without a border a match is not a subtle bug, it is an invisible control.
     */
    @Test fun noFilledControlSharesAParentTone() {
        val parents = mapOf("the page" to OrbitaColors.BG, "a card or dialog" to OrbitaColors.PANEL)
        val fills = mapOf(
            "a secondary button" to OrbitaColors.CONTROL,
            "a pressed secondary button" to OrbitaColors.CONTROL_PRESSED,
            "a pressed danger button" to OrbitaColors.DANGER_PRESSED,
            "a pressed quiet danger button" to OrbitaColors.ERROR_BG,
            "the primary button" to OrbitaColors.MINT,
            "the notice band" to OrbitaColors.MESSAGE,
        )
        for ((control, fill) in fills) {
            for ((parent, tone) in parents) {
                assertTrue("$control is invisible on $parent", fill != tone)
            }
        }
        // The danger button and the field both recess, and both are only ever built into a card or a
        // dialog, so they may take the page tone but never the raised one.
        assertTrue("a danger button is invisible in its card", OrbitaColors.DANGER_BG != OrbitaColors.PANEL)
        assertTrue("a field is invisible in its dialog", OrbitaColors.BG != OrbitaColors.PANEL)
    }

    @Test fun recordingStatusesAreSpanishAndUnknownOnesPassThrough() {
        assertEquals("Transcrita", AgendaCopy.recordingStatus("completed"))
        assertEquals("Necesita revisión", AgendaCopy.recordingStatus("review"))
        assertEquals("Transcribiendo", AgendaCopy.recordingStatus("processing"))
        assertEquals("future_state", AgendaCopy.recordingStatus("future_state"))
        for (status in MobileMeetingStatus.values()) assertTrue(AgendaCopy.phoneStatus(status).isNotBlank())
    }

    @Test fun phoneRecordingLineKeepsTheOriginalPrecedence() {
        val recorded = MobileMeetingStatus.RECORDED
        val problem = JSONObject().put("provider", "deepgram").put("problem", 413)
        val queued = JSONObject().put("provider", "speechmatics")
        assertEquals("Grabada · la subida necesita atención (HTTP 413)",
            AgendaCopy.phoneRecordingLine(recorded, problem, staging = true, uploaded = true))
        assertEquals("Grabada · en cola para staging", AgendaCopy.phoneRecordingLine(recorded, queued, staging = true, uploaded = true))
        assertEquals("Grabada · en cola para Speechmatics · UE",
            AgendaCopy.phoneRecordingLine(recorded, queued, staging = false, uploaded = true))
        assertEquals("Grabada · subida a tu cuenta", AgendaCopy.phoneRecordingLine(recorded, null, staging = false, uploaded = true))
        assertEquals("Interrumpida · solo en este teléfono",
            AgendaCopy.phoneRecordingLine(MobileMeetingStatus.INTERRUPTED, null, staging = false, uploaded = false))
    }

    @Test fun deletePhoneCopyMessageNamesOnlyWhatApplies() {
        val plain = AgendaCopy.deletePhoneCopyMessage(queued = false, uploaded = false)
        assertTrue(plain.contains("No se puede deshacer"))
        assertFalse(plain.contains("subida"))
        assertFalse(plain.contains("subiste"))
        assertTrue(AgendaCopy.deletePhoneCopyMessage(queued = true, uploaded = false).contains("Su subida pendiente se cancela."))
        assertTrue(AgendaCopy.deletePhoneCopyMessage(queued = false, uploaded = true).contains("ya subiste a tu cuenta no cambia"))
    }

    @Test fun datesReadInChileanSpanish() {
        val today = LocalDate.parse("2026-11-27")
        assertEquals("viernes 27 de noviembre", AgendaCopy.dayLabel(today, today))
        assertEquals("lunes 4 de enero de 2027", AgendaCopy.dayLabel(LocalDate.parse("2027-01-04"), today))
        assertEquals("10:00 – 10:30", AgendaCopy.timeRange(at("2026-11-27", "10:00"), at("2026-11-27", "10:30")))
        assertEquals("27/11 23:30 – 28/11 00:15", AgendaCopy.timeRange(at("2026-11-27", "23:30"), at("2026-11-28", "00:15")))
        assertEquals("31/12 23:00 – 01/01 01:00 (2027)", AgendaCopy.timeRange(at("2026-12-31", "23:00"), at("2027-01-01", "01:00")))
        assertEquals("27/11", AgendaCopy.rowDate(at("2026-11-27", "09:05")))
        assertEquals("09:05", AgendaCopy.rowTime(at("2026-11-27", "09:05")))
        assertEquals("Sincronizado a las 14:03:09", AgendaCopy.syncedAt(LocalTime.of(14, 3, 9, 500)))
    }

    @Test fun providerNamesAndTypedConfirmationStayStable() {
        assertEquals("ElevenLabs Scribe v2", AgendaCopy.providerName("elevenlabs"))
        assertEquals("Deepgram", AgendaCopy.providerName("deepgram"))
        assertEquals("Speechmatics · UE", AgendaCopy.providerName("speechmatics"))
        // The typed word is a server contract and stays English even though the screen is Spanish.
        assertEquals("DELETE", ACCOUNT_DELETION_CONFIRMATION)
    }

    /** Grafito claro (light mode) keeps the same text >= 4.5:1 and state >= 3:1 pairs as Grafito oscuro. */
    @Test fun lightPaletteKeepsTheSamePairings() {
        val p = OrbitaColors.LIGHT
        assertFalse(p.night)
        assertNotEquals(0xFFFFFFFF.toInt(), p.BG)
        val text = listOf(p.TEXT to p.BG, p.TEXT to p.PANEL, p.TEXT to p.MESSAGE, p.TEXT to p.PRESSED,
            p.MUTED to p.BG, p.MUTED to p.PANEL, p.MINT to p.BG, p.MINT to p.PANEL, p.MINT to p.PRESSED,
            p.ON_MINT to p.MINT, p.ON_MINT to p.MINT_PRESSED, p.DANGER_TEXT to p.DANGER_BG,
            p.DANGER_TEXT to p.DANGER_PRESSED, p.DANGER_TEXT to p.ERROR_BG, p.DANGER_TEXT to p.BG,
            p.DANGER_TEXT to p.PANEL, p.RECORDING to p.BG, p.RECORDING to p.PANEL,
            p.TEXT to p.CONTROL, p.TEXT to p.CONTROL_PRESSED)
        for ((fg, bg) in text) assertTrue("light %08x on %08x".format(fg, bg), contrastRatio(fg, bg) >= 4.5)
        for ((fg, bg) in listOf(p.ACCENT to p.BG, p.ACCENT to p.PANEL, p.RED to p.BG, p.RED to p.PANEL))
            assertTrue("light %08x on %08x".format(fg, bg), contrastRatio(fg, bg) >= 3.0)
        // Every tone a filled control or press can take differs from the page and from a card.
        for (tone in listOf(p.CONTROL, p.CONTROL_PRESSED)) { assertNotEquals(p.BG, tone); assertNotEquals(p.PANEL, tone) }
    }
}
