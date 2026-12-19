package io.github.dcostap.anvil

import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class FrostTest {
    @get:Rule val rule = createComposeRule()

    @Test
    fun stripTracksTheListWhenTheKeyboardClosesAndOpens() {
        val list = LazyListState()
        val dock = 120.dp
        var viewport by mutableStateOf(320.dp)
        rule.setContent {
            MaterialTheme {
                Box(Modifier.size(300.dp, viewport).background(MaterialTheme.colorScheme.surface).testTag("screen")) {
                    val behind = rememberGraphicsLayer()
                    LazyColumn(Modifier.fillMaxSize().drawWithContent {
                        behind.record { this@drawWithContent.drawContent() }
                        drawLayer(behind)
                    }, list, reverseLayout = true, contentPadding = PaddingValues(bottom = dock + 12.dp)) {
                        item { Box(Modifier.fillMaxWidth(0.5f).height(800.dp).background(Color.Black)) }
                    }
                    Frost(behind, list, dock)
                }
            }
        }

        // The row covers the left half. Its edge only crosses the strip after a scroll.
        val height = with(rule.density) { dock.roundToPx() }
        fun checkStrip(empty: Boolean) {
            val image = rule.onNodeWithTag("screen").captureToImage().toPixelMap()
            // The final line stays clear at rest. While scrolling, it softens before it reaches the dock.
            val line = with(rule.density) { 24.dp.roundToPx() }
            val x = image.width / 4
            val clear = image[x, image.height - height - 3 * line].red
            val above = image[x, image.height - height - line].red
            val y = image.height - height / 2
            val left = image[x, y].red
            val right = image[image.width * 3 / 4, y].red
            if (empty) {
                assertEquals(clear, above, 0.01f)
                assertEquals(right, left, 0.01f)
            } else {
                assertTrue("The transition should span more than one line", clear < above && above < left)
                assertTrue(left < right)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    val edge = image[image.width / 2, y].red
                    assertTrue(left < edge && edge < right)
                }
            }
        }

        checkStrip(empty = true)
        viewport = 560.dp
        checkStrip(empty = true)
        rule.runOnIdle { list.requestScrollToItem(0, height) }
        checkStrip(empty = false)
        viewport = 320.dp
        checkStrip(empty = false)
        rule.runOnIdle { list.requestScrollToItem(0) }
        checkStrip(empty = true)
    }
}
