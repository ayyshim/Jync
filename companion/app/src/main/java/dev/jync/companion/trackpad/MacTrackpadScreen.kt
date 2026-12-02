package dev.jync.companion.trackpad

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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Dedicated "Mac Remote / Trackpad & Keyboard" UI:
 * - Single-finger drag: relative cursor movement (dx/dy)
 * - Single-finger quick tap: left click
 * - Two-finger quick tap: right click
 * - Two-finger drag: vertical and horizontal scrolling
 * - Shortcut strip & text input bar: macOS CGEvent keyboard injection
 */
@Composable
fun MacTrackpadScreen(modifier: Modifier = Modifier) {
    var inputText by remember { mutableStateOf("") }
    var lastGestureLabel by remember { mutableStateOf("Touch pad to control Mac cursor") }

    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Multi-touch Trackpad Surface
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(20.dp))
                .background(MaterialTheme.colorScheme.surfaceVariant)
                .border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(20.dp))
                .pointerInput(Unit) {
                    awaitPointerEventScope {
                        var maxPointersInGesture = 0
                        var totalDistance = 0f
                        var gestureStartTime = 0L

                        while (true) {
                            val event = awaitPointerEvent()
                            val active = event.changes.filter { it.pressed }

                            if (active.isNotEmpty()) {
                                if (maxPointersInGesture == 0) {
                                    gestureStartTime = System.currentTimeMillis()
                                    totalDistance = 0f
                                }
                                if (active.size > maxPointersInGesture) {
                                    maxPointersInGesture = active.size
                                }

                                if (active.size == 1) {
                                    val c = active[0]
                                    val dx = c.position.x - c.previousPosition.x
                                    val dy = c.position.y - c.previousPosition.y
                                    totalDistance += abs(dx) + abs(dy)
                                    if (abs(dx) > 0.4f || abs(dy) > 0.4f) {
                                        TrackpadSender.sendMouseMove(dx.roundToInt(), dy.roundToInt())
                                        lastGestureLabel = "Move (${dx.roundToInt()}, ${dy.roundToInt()})"
                                    }
                                    c.consume()
                                } else if (active.size >= 2) {
                                    val dx = active.map { it.position.x - it.previousPosition.x }.average().toFloat()
                                    val dy = active.map { it.position.y - it.previousPosition.y }.average().toFloat()
                                    totalDistance += abs(dx) + abs(dy)
                                    if (abs(dx) > 0.6f || abs(dy) > 0.6f) {
                                        TrackpadSender.sendScroll((dx * 2f).roundToInt(), (dy * 2f).roundToInt())
                                        lastGestureLabel = "2-Finger Scroll (${dx.roundToInt()}, ${dy.roundToInt()})"
                                    }
                                    active.forEach { it.consume() }
                                }
                            } else if (maxPointersInGesture > 0) {
                                // All fingers lifted — detect 1-finger left tap or 2-finger right tap.
                                val elapsed = System.currentTimeMillis() - gestureStartTime
                                if (elapsed < 260L && totalDistance < 24f) {
                                    if (maxPointersInGesture == 1) {
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_LEFT,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        lastGestureLabel = "Left Click"
                                    } else {
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_RIGHT,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        lastGestureLabel = "Right Click (2-Finger Tap)"
                                    }
                                }
                                maxPointersInGesture = 0
                                totalDistance = 0f
                            }
                        }
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text(
                    text = "Wireless Mac Trackpad",
                    style = MaterialTheme.typography.titleMedium
                )
                Text(
                    text = "1-finger move/tap • 2-finger right-click & scroll",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(top = 4.dp, start = 16.dp, end = 16.dp)
                )
                Text(
                    text = lastGestureLabel,
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.padding(top = 10.dp)
                )
            }
        }

        // Dedicated Left / Right Click Buttons
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            FilledTonalButton(
                onClick = {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Left Click"
                },
                modifier = Modifier.weight(1f).height(44.dp)
            ) {
                Text("Left Click")
            }
            FilledTonalButton(
                onClick = {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Right Click"
                },
                modifier = Modifier.weight(1f).height(44.dp)
            ) {
                Text("Right Click")
            }
        }

        // Quick macOS Shortcut Bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            ShortcutChip("⌘ Space") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_SPACE, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ Tab") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_TAB, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ C") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_C, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ V") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_V, TrackpadSender.MOD_CMD) }
            ShortcutChip("⌘ Z") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_Z, TrackpadSender.MOD_CMD) }
            ShortcutChip("Esc") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_ESCAPE) }
            ShortcutChip("⌫") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_DELETE) }
            ShortcutChip("↵") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_RETURN) }
        }

        // Soft Keyboard Input Bar -> CGEvent Unicode Injection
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
                modifier = Modifier.weight(1f)
            )
            Button(
                onClick = {
                    if (inputText.isNotEmpty()) {
                        TrackpadSender.sendText(inputText)
                        lastGestureLabel = "Typed \"${inputText.take(20)}\""
                        inputText = ""
                    }
                }
            ) {
                Text("Send")
            }
        }
    }
}

@Composable
private fun ShortcutChip(label: String, onClick: () -> Unit) {
    OutlinedButton(onClick = onClick) {
        Text(label)
    }
}
