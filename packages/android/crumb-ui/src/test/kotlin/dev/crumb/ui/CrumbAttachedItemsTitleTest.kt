package dev.crumb.ui

import android.app.Activity
import android.widget.LinearLayout
import android.widget.TextView
import dev.crumb.core.CrumbDiagnosticsOptions
import dev.crumb.core.CrumbEvidenceCategory
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class CrumbAttachedItemsTitleTest {
    /** The defect this fixes: the title was a constant "22 items" above five rows. */
    @Test
    fun theTitleCountsTheRowsListedBelowIt() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val diagnostics = OnDemandDiagnosticsCollector.capture(
            context = activity,
            location = "SyntheticActivity",
            options = CrumbDiagnosticsOptions(),
            evidence = CrumbEvidenceCategory.entries.toSet(),
            screenContext = null,
            collect = { throw SecurityException("synthetic permission failure") },
        )

        val card = CrumbReporter.attachmentCard(activity, diagnostics)

        val children = (0 until card.childCount).map(card::getChildAt)
        val rows = children.filterIsInstance<LinearLayout>().size
        val title = children.filterIsInstance<TextView>().first().text.toString()
        assertEquals(5, rows)
        assertEquals("What’s attached · $rows items", title)
    }
}
