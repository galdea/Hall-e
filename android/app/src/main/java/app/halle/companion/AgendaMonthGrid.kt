package app.halle.companion

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.doOnLayout
import java.time.LocalDate
import java.time.YearMonth
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.time.format.TextStyle
import java.time.temporal.WeekFields

/** A day tap updates the agenda. Creating an event is a separate action inside that agenda. */
internal class AgendaMonthGrid(
    context: Context, month: YearMonth, selected: LocalDate?, navigate: (YearMonth) -> Unit, select: (LocalDate) -> Unit,
) : LinearLayout(context) {
    init {
        orientation = VERTICAL
        val locale = resources.configuration.locales[0]
        val header = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
        fun changeMonth(label: String, symbol: String, offset: Long) = Button(context).apply {
            text = symbol; contentDescription = label
            setOnClickListener { navigate(month.plusMonths(offset)) }
        }
        header.addView(changeMonth("Previous month", "‹", -1))
        header.addView(TextView(context).apply {
            text = month.format(DateTimeFormatter.ofPattern("LLLL yyyy", locale))
            textSize = 17f; gravity = Gravity.CENTER
        }, LayoutParams(0, -2, 1f))
        header.addView(changeMonth("Next month", "›", 1))
        addView(header)
        val firstWeekday = WeekFields.of(locale).firstDayOfWeek
        val weekdays = LinearLayout(context)
        repeat(7) { i ->
            weekdays.addView(TextView(context).apply {
                text = firstWeekday.plus(i.toLong()).getDisplayName(TextStyle.SHORT_STANDALONE, locale)
                gravity = Gravity.CENTER; textSize = 12f
            }, LayoutParams(0, -2, 1f))
        }
        addView(weekdays)
        val first = month.atDay(1)
        val blank = Math.floorMod(first.dayOfWeek.value - firstWeekday.value, 7)
        val weeks = (blank + month.lengthOfMonth() + 6) / 7
        val height = (44 * resources.displayMetrics.density).toInt()
        repeat(weeks) { week ->
            val row = LinearLayout(context)
            repeat(7) { column ->
                val day = week * 7 + column + 1 - blank
                val cell: View = if (day !in 1..month.lengthOfMonth()) View(context) else {
                    val date = month.atDay(day)
                    Button(context, null, android.R.attr.borderlessButtonStyle).apply {
                        text = day.toString()
                        contentDescription = date.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL).withLocale(locale))
                        setPadding(0, 0, 0, 0); minWidth = 0; minimumWidth = 0
                        isSelected = date == selected
                        if (isSelected) {
                            setTypeface(typeface, Typeface.BOLD)
                            setTextColor(Color.rgb(0, 88, 75)); setBackgroundColor(Color.rgb(223, 241, 232))
                        }
                        setOnClickListener { select(date) }
                    }
                }
                row.addView(cell, LayoutParams(0, height, 1f))
            }
            addView(row)
        }
    }
}

/** A date tap rebuilds the agenda's ScrollView. Reveal the new row after the replacement is laid out. */
internal fun LinearLayout.revealGoogleEventRow() {
    val row = findViewWithTag<View>(GOOGLE_EVENT_ROW) ?: return
    row.doOnLayout {
        val bounds = android.graphics.Rect()
        row.getDrawingRect(bounds)
        row.requestRectangleOnScreen(bounds, true)
    }
}
internal const val GOOGLE_EVENT_ROW = "selected-day-create-google-event"
