package dev.jync.companion.trackpad

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * Full Apple Magic Trackpad multi-touch gesture surface for Android:
 * - 1 finger move: smooth accelerated pointer movement
 * - 1 finger tap / double-tap: left click / double click
 * - 1 finger tap-and-drag: left mouse drag (windows, selection)
 * - 2 finger tap: right click (context menu)
 * - 2 finger drag: smooth vertical & horizontal scrolling
 * - 2 finger pinch in/out: Zoom out / Zoom in (⌘- / ⌘+)
 * - 3 finger swipe up/down: Mission Control / App Exposé (or 3-finger window drag toggle)
 * - 3 finger swipe left/right: Switch macOS Spaces (⌃→ / ⌃←)
 * - 4 finger pinch / spread: Spotlight / Show Desktop
 */
@Composable
fun MacTrackpadScreen(modifier: Modifier = Modifier) {
    var inputText by remember { mutableStateOf("") }
    var lastGestureLabel by remember { mutableStateOf("Ready • 1F Move • 2F Scroll/Pinch • 3F Spaces • 4F Desktop") }
    var threeFingerDragMode by remember { mutableStateOf(false) }
    var activePoints by remember { mutableStateOf<List<Offset>>(emptyList()) }

    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        // Header + 3-Finger Drag Mode Toggle
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column {
                Text("Mac Trackpad", style = MaterialTheme.typography.titleMedium)
                Text(
                    lastGestureLabel,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                    maxLines = 1
                )
            }
            FilterChip(
                selected = threeFingerDragMode,
                onClick = { threeFingerDragMode = !threeFingerDragMode },
                label = { Text(if (threeFingerDragMode) "3F Drag" else "3F Spaces") }
            )
        }

        // Interactive Matte Glass Multi-Touch Trackpad Surface
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(24.dp))
                .background(
                    Brush.verticalGradient(
                        listOf(Color(0xFF131A2D), Color(0xFF0D1322))
                    )
                )
                .border(1.dp, Color(0xFF283454), RoundedCornerShape(24.dp))
                .pointerInput(threeFingerDragMode) {
                    awaitPointerEventScope {
                        var maxPointers = 0
                        var totalDistance = 0f
                        var gestureStartTime = 0L
                        var lastSingleTapUpTime = 0L
                        var isTapDragging = false
                        var isThreeFingerDragging = false
                        var multiSwipeTriggered = false

                        var accumDx = 0f
                        var accumDy = 0f
                        var prevTwoFingerSpan = 0f
                        var accumPinch = 0f
                        var prevFourFingerSpread = 0f

                        while (true) {
                            val event = awaitPointerEvent()
                            val active = event.changes.filter { it.pressed }
                            activePoints = active.map { it.position }

                            if (active.isNotEmpty()) {
                                val now = System.currentTimeMillis()
                                if (maxPointers == 0) {
                                    gestureStartTime = now
                                    totalDistance = 0f
                                    accumDx = 0f
                                    accumDy = 0f
                                    prevTwoFingerSpan = 0f
                                    accumPinch = 0f
                                    prevFourFingerSpread = 0f
                                    multiSwipeTriggered = false

                                    // Tap-and-drag detection: touching down right after a quick single tap
                                    if (active.size == 1 && (now - lastSingleTapUpTime) in 35L..260L) {
                                        isTapDragging = true
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_LEFT,
                                            TrackpadSender.STATE_DOWN
                                        )
                                        lastGestureLabel = "1F Dragging"
                                    }
                                }

                                if (active.size > maxPointers) {
                                    maxPointers = active.size
                                    if (maxPointers > 1 && isTapDragging) {
                                        isTapDragging = false
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_LEFT,
                                            TrackpadSender.STATE_UP
                                        )
                                    }
                                }

                                when (active.size) {
                                    1 -> {
                                        val c = active[0]
                                        val dx = c.position.x - c.previousPosition.x
                                        val dy = c.position.y - c.previousPosition.y
                                        totalDistance += abs(dx) + abs(dy)
                                        if (abs(dx) > 0.35f || abs(dy) > 0.35f) {
                                            TrackpadSender.sendMouseMove(dx.roundToInt(), dy.roundToInt())
                                            if (!isTapDragging) lastGestureLabel = "1F Pointer"
                                        }
                                        c.consume()
                                    }

                                    2 -> {
                                        val p0 = active[0]
                                        val p1 = active[1]
                                        val dx = ((p0.position.x - p0.previousPosition.x) + (p1.position.x - p1.previousPosition.x)) * 0.5f
                                        val dy = ((p0.position.y - p0.previousPosition.y) + (p1.position.y - p1.previousPosition.y)) * 0.5f
                                        totalDistance += abs(dx) + abs(dy)

                                        // Pinch-to-zoom calculation
                                        val span = hypot(p0.position.x - p1.position.x, p0.position.y - p1.position.y)
                                        if (prevTwoFingerSpan > 0f) {
                                            val deltaSpan = span - prevTwoFingerSpan
                                            accumPinch += deltaSpan
                                            if (accumPinch > 95f) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_IN)
                                                lastGestureLabel = "2F Pinch Zoom In (⌘+)"
                                                accumPinch = 0f
                                            } else if (accumPinch < -95f) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_OUT)
                                                lastGestureLabel = "2F Pinch Zoom Out (⌘-)"
                                                accumPinch = 0f
                                            } else if (abs(deltaSpan) < 8f && (abs(dx) > 0.5f || abs(dy) > 0.5f)) {
                                                TrackpadSender.sendScroll((dx * 2.2f).roundToInt(), (dy * 2.2f).roundToInt())
                                                lastGestureLabel = "2F Scroll"
                                            }
                                        }
                                        prevTwoFingerSpan = span
                                        active.forEach { it.consume() }
                                    }

                                    3 -> {
                                        val dx = active.map { it.position.x - it.previousPosition.x }.average().toFloat()
                                        val dy = active.map { it.position.y - it.previousPosition.y }.average().toFloat()
                                        totalDistance += abs(dx) + abs(dy)

                                        if (threeFingerDragMode) {
                                            if (!isThreeFingerDragging) {
                                                isThreeFingerDragging = true
                                                TrackpadSender.sendMouseButton(
                                                    TrackpadSender.BUTTON_LEFT,
                                                    TrackpadSender.STATE_DOWN
                                                )
                                            }
                                            if (abs(dx) > 0.4f || abs(dy) > 0.4f) {
                                                TrackpadSender.sendMouseMove(dx.roundToInt(), dy.roundToInt())
                                                lastGestureLabel = "3F Window Drag"
                                            }
                                        } else if (!multiSwipeTriggered) {
                                            accumDx += dx
                                            accumDy += dy
                                            val threshold = 110f
                                            if (abs(accumDy) > threshold && abs(accumDy) > abs(accumDx)) {
                                                multiSwipeTriggered = true
                                                if (accumDy < 0) {
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                                    lastGestureLabel = "3F Up → Mission Control"
                                                } else {
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                    lastGestureLabel = "3F Down → App Exposé"
                                                }
                                            } else if (abs(accumDx) > threshold && abs(accumDx) > abs(accumDy)) {
                                                multiSwipeTriggered = true
                                                if (accumDx < 0) {
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                                    lastGestureLabel = "3F Left → Next Space"
                                                } else {
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                                    lastGestureLabel = "3F Right → Previous Space"
                                                }
                                            }
                                        }
                                        active.forEach { it.consume() }
                                    }

                                    else -> {
                                        // 4+ fingers: pinch = Spotlight/Launchpad, spread = Show Desktop
                                        val cx = active.map { it.position.x }.average().toFloat()
                                        val cy = active.map { it.position.y }.average().toFloat()
                                        val avgSpread = active.map { hypot(it.position.x - cx, it.position.y - cy) }.average().toFloat()
                                        if (prevFourFingerSpread > 0f && !multiSwipeTriggered) {
                                            val delta = avgSpread - prevFourFingerSpread
                                            if (delta > 60f) {
                                                multiSwipeTriggered = true
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SHOW_DESKTOP)
                                                lastGestureLabel = "4F Spread → Show Desktop"
                                            } else if (delta < -60f) {
                                                multiSwipeTriggered = true
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_LAUNCHPAD)
                                                lastGestureLabel = "4F Pinch → Spotlight"
                                            }
                                        } else if (prevFourFingerSpread == 0f) {
                                            prevFourFingerSpread = avgSpread
                                        }
                                        active.forEach { it.consume() }
                                    }
                                }
                            } else if (maxPointers > 0) {
                                val elapsed = System.currentTimeMillis() - gestureStartTime
                                if (isTapDragging) {
                                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_UP)
                                    isTapDragging = false
                                    lastSingleTapUpTime = 0L
                                } else if (isThreeFingerDragging) {
                                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_UP)
                                    isThreeFingerDragging = false
                                } else if (elapsed < 260L && totalDistance < 26f) {
                                    when (maxPointers) {
                                        1 -> {
                                            val now = System.currentTimeMillis()
                                            if (now - lastSingleTapUpTime in 30L..290L) {
                                                TrackpadSender.sendMouseButton(
                                                    TrackpadSender.BUTTON_LEFT,
                                                    TrackpadSender.STATE_DOUBLE_CLICK
                                                )
                                                lastGestureLabel = "Double Click"
                                                lastSingleTapUpTime = 0L
                                            } else {
                                                TrackpadSender.sendMouseButton(
                                                    TrackpadSender.BUTTON_LEFT,
                                                    TrackpadSender.STATE_CLICK
                                                )
                                                lastGestureLabel = "Left Click"
                                                lastSingleTapUpTime = now
                                            }
                                        }
                                        2 -> {
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_RIGHT,
                                                TrackpadSender.STATE_CLICK
                                            )
                                            lastGestureLabel = "2F Tap → Right Click"
                                        }
                                        3 -> {
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_MIDDLE,
                                                TrackpadSender.STATE_CLICK
                                            )
                                            lastGestureLabel = "3F Tap → Middle Click"
                                        }
                                    }
                                }
                                maxPointers = 0
                                totalDistance = 0f
                                prevTwoFingerSpan = 0f
                                prevFourFingerSpread = 0f
                            }
                        }
                    }
                }
        ) {
            // Subtle dot grid + live multi-finger glowing indicators
            Canvas(modifier = Modifier.fillMaxSize()) {
                val step = 28.dp.toPx()
                val dotColor = Color(0x2294A3B8)
                var x = step
                while (x < size.width) {
                    var y = step
                    while (y < size.height) {
                        drawCircle(color = dotColor, radius = 1.5f, center = Offset(x, y))
                        y += step
                    }
                    x += step
                }

                for (pt in activePoints) {
                    drawCircle(
                        color = Color(0x406366F1),
                        radius = 44f,
                        center = pt
                    )
                    drawCircle(
                        color = Color(0xFF38BDF8),
                        radius = 28f,
                        center = pt,
                        style = Stroke(width = 3f)
                    )
                }
            }

            // Quiet centered gesture guide when idle
            if (activePoints.isEmpty()) {
                Surface(
                    color = Color(0x660B0E17),
                    shape = CircleShape,
                    modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 14.dp)
                ) {
                    Text(
                        text = "1F Move/Tap • 2F Scroll/Pinch • 3F Mission Control/Spaces • 4F Desktop",
                        style = MaterialTheme.typography.labelSmall,
                        color = Color(0xFFB6C2E2),
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                    )
                }
            }
        }

        // Dedicated Click + History Nav Row
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            OutlinedButton(
                onClick = {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Left Click"
                },
                modifier = Modifier.weight(1f).height(42.dp)
            ) { Text("Left") }
            OutlinedButton(
                onClick = {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Right Click"
                },
                modifier = Modifier.weight(1f).height(42.dp)
            ) { Text("Right") }
            OutlinedButton(
                onClick = {
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_BACK)
                    lastGestureLabel = "Back (⌘[)"
                },
                modifier = Modifier.height(42.dp)
            ) { Text("◁") }
            OutlinedButton(
                onClick = {
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_FORWARD)
                    lastGestureLabel = "Forward (⌘])"
                },
                modifier = Modifier.height(42.dp)
            ) { Text("▷") }
        }

        // Quick macOS Shortcuts Strip
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            ShortcutChip("Mission Ctrl") { TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL) }
            ShortcutChip("⌘ Space") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_SPACE, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ Tab") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_TAB, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ C") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_C, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ V") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_V, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ Z") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_Z, TrackpadSender.MOD_CMD) }
            ShortcutChip("Esc") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_ESCAPE) }
            ShortcutChip("⌫") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_DELETE) }
            ShortcutChip("↵") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_RETURN) }
        }

        // Soft Keyboard Bar
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            OutlinedTextField(
                value = inputText,
                onValueChange = { inputText = it },
                placeholder = { Text("Type text to send to Mac…") },
                singleLine = true,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier.weight(1f)
            )
            Button(
                onClick = {
                    if (inputText.isNotEmpty()) {
                        TrackpadSender.sendText(inputText)
                        lastGestureLabel = "Typed \"${inputText.take(18)}\""
                        inputText = ""
                    }
                },
                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF6366F1)),
                shape = RoundedCornerShape(14.dp)
            ) {
                Text("Send")
            }
        }
    }
}

@Composable
private fun ShortcutChip(label: String, onClick: () -> Unit) {
    OutlinedButton(
        onClick = onClick,
        shape = RoundedCornerShape(12.dp)
    ) {
        Text(label, style = MaterialTheme.typography.labelMedium)
    }
}
