package dev.jync.companion.trackpad

import android.content.res.Configuration
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ViewCarousel
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.deck.DeckApp
import dev.jync.companion.deck.DeckEmptyState
import dev.jync.companion.deck.DeckIconGrid
import dev.jync.companion.deck.DeckStateLegend
import dev.jync.companion.deck.DeckStore
import dev.jync.companion.deck.DeckWindowActionDialog
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * Full Apple Magic Trackpad multi-touch surface with integrated Mac Deck:
 * - Portrait mode: stationary single-finger press-and-hold (~480ms) reveals the 3-column Deck overlay.
 * - Landscape mode: 70% Trackpad (left) + 30% scrollable 3-per-row Deck grid (right).
 */
@Composable
fun MacTrackpadScreen(modifier: Modifier = Modifier) {
    val configuration = LocalConfiguration.current
    val isLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    val isConnected by MuxServer.isConnected.collectAsState()
    val deckApps by DeckStore.apps.collectAsState()

    var inputText by remember { mutableStateOf("") }
    var lastGestureLabel by remember { mutableStateOf("1F Move · 2F Scroll/Pinch · 3F Spaces · 4F Desktop") }
    var threeFingerDragMode by remember { mutableStateOf(false) }
    var showPortraitDeckOverlay by remember { mutableStateOf(false) }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }

    if (isLandscape) {
        // Landscape Mode: 70% Trackpad (left) + 30% Scrollable 3-column Deck Grid (right)
        Row(
            modifier = modifier
                .fillMaxSize()
                .padding(horizontal = 12.dp, vertical = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Column(
                modifier = Modifier
                    .weight(0.70f)
                    .fillMaxHeight(),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.weight(1f)
                    ) {
                        Text(
                            text = "Trackpad",
                            color = Color.White,
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Bold
                        )
                        Text(
                            text = lastGestureLabel,
                            color = Color(0xFF5EEAD4),
                            fontSize = 11.5.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }

                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        GlassActionPill(
                            label = if (threeFingerDragMode) "3F Drag" else "3F Spaces",
                            selected = threeFingerDragMode,
                            onClick = { threeFingerDragMode = !threeFingerDragMode }
                        )
                        GlassActionPill(
                            label = "Left",
                            onClick = {
                                TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                                lastGestureLabel = "Left Click"
                            }
                        )
                        GlassActionPill(
                            label = "Right",
                            onClick = {
                                TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                                lastGestureLabel = "Right Click"
                            }
                        )
                    }
                }

                MultiTouchTrackpadSurface(
                    threeFingerDragMode = threeFingerDragMode,
                    enableHoldForDeck = false,
                    onGestureLabel = { lastGestureLabel = it },
                    onHoldForDeckTriggered = {},
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                )
            }

            // 30% Right-Hand Scrollable 3-Per-Row Deck Rail
            Column(
                modifier = Modifier
                    .weight(0.30f)
                    .fillMaxHeight()
                    .clip(RoundedCornerShape(20.dp))
                    .background(Color.White.copy(alpha = 0.06f))
                    .border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(20.dp))
                    .padding(horizontal = 8.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        text = "Deck",
                        color = Color.White,
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold
                    )
                    DeckStateLegend(compact = true, modifier = Modifier.width(96.dp))
                }

                if (deckApps.isEmpty()) {
                    DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
                } else {
                    DeckIconGrid(
                        apps = deckApps,
                        compact = true,
                        onTap = { app ->
                            lastGestureLabel = DeckStore.performPrimaryTap(app)
                        },
                        onLongPress = { app ->
                            if (app.isRunning) actionTarget = app
                            else lastGestureLabel = DeckStore.performPrimaryTap(app)
                        },
                        modifier = Modifier.weight(1f)
                    )
                }
            }
        }
    } else {
        // Portrait Mode: Large Multi-Touch Trackpad with Press-and-Hold Deck Overlay
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(modifier = Modifier.weight(1f).padding(end = 8.dp)) {
                    Text(
                        text = "Mac Trackpad",
                        color = Color.White,
                        fontSize = 22.sp,
                        fontWeight = FontWeight.Bold,
                        letterSpacing = (-0.4).sp
                    )
                    Text(
                        text = lastGestureLabel,
                        color = Color(0xFF5EEAD4),
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    GlassActionPill(
                        label = "Deck",
                        selected = showPortraitDeckOverlay,
                        onClick = { showPortraitDeckOverlay = !showPortraitDeckOverlay }
                    )
                    GlassActionPill(
                        label = if (threeFingerDragMode) "3F Drag" else "3F Spaces",
                        selected = threeFingerDragMode,
                        onClick = { threeFingerDragMode = !threeFingerDragMode }
                    )
                }
            }

            // Trackpad + Press-and-Hold Frosted Deck Overlay
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
            ) {
                MultiTouchTrackpadSurface(
                    threeFingerDragMode = threeFingerDragMode,
                    enableHoldForDeck = !showPortraitDeckOverlay,
                    onGestureLabel = { lastGestureLabel = it },
                    onHoldForDeckTriggered = {
                        showPortraitDeckOverlay = true
                        lastGestureLabel = "Deck opened (hold pad)"
                    },
                    modifier = Modifier.fillMaxSize()
                )

                androidx.compose.animation.AnimatedVisibility(
                    visible = showPortraitDeckOverlay,
                    enter = fadeIn() + scaleIn(initialScale = 0.94f),
                    exit = fadeOut() + scaleOut(targetScale = 0.94f),
                    modifier = Modifier.fillMaxSize()
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .clip(RoundedCornerShape(24.dp))
                            .background(Color(0xEE120F24))
                            .border(1.dp, Color.White.copy(alpha = 0.18f), RoundedCornerShape(24.dp))
                            .padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Apps,
                                    contentDescription = null,
                                    tint = Color(0xFFFBBF24),
                                    modifier = Modifier.size(18.dp)
                                )
                                Text(
                                    text = "Mac Deck",
                                    color = Color.White,
                                    fontSize = 15.sp,
                                    fontWeight = FontWeight.Bold
                                )
                            }
                            IconButton(
                                onClick = { showPortraitDeckOverlay = false },
                                modifier = Modifier.size(30.dp)
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Close,
                                    contentDescription = "Close Deck",
                                    tint = Color.White.copy(alpha = 0.8f),
                                    modifier = Modifier.size(18.dp)
                                )
                            }
                        }

                        DeckStateLegend(compact = false)

                        if (deckApps.isEmpty()) {
                            DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
                        } else {
                            DeckIconGrid(
                                apps = deckApps,
                                compact = false,
                                onTap = { app ->
                                    lastGestureLabel = DeckStore.performPrimaryTap(app)
                                },
                                onLongPress = { app ->
                                    if (app.isRunning) actionTarget = app
                                    else lastGestureLabel = DeckStore.performPrimaryTap(app)
                                },
                                modifier = Modifier.weight(1f)
                            )
                        }
                    }
                }
            }

            // Dedicated Click + History Navigation Row
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                TrackpadButton(
                    label = "Left Click",
                    modifier = Modifier.weight(1f)
                ) {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Left Click"
                }
                TrackpadButton(
                    label = "Right Click",
                    modifier = Modifier.weight(1f)
                ) {
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Right Click"
                }
                TrackpadIconButton(icon = Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Back") {
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_BACK)
                    lastGestureLabel = "Back (⌘[)"
                }
                TrackpadIconButton(icon = Icons.AutoMirrored.Rounded.ArrowForward, contentDescription = "Forward") {
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_FORWARD)
                    lastGestureLabel = "Forward (⌘])"
                }
            }

            // Quick macOS Shortcuts Strip
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(7.dp)
            ) {
                GlassActionPill("Mission Ctrl", icon = Icons.Rounded.ViewCarousel) {
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                    lastGestureLabel = "Mission Control"
                }
                GlassActionPill("⌘ Space") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_SPACE, TrackpadSender.MOD_CMD) }
                GlassActionPill("⌘ Tab") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_TAB, TrackpadSender.MOD_CMD) }
                GlassActionPill("⌘ C") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_C, TrackpadSender.MOD_CMD) }
                GlassActionPill("⌘ V") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_V, TrackpadSender.MOD_CMD) }
                GlassActionPill("⌘ Z") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_Z, TrackpadSender.MOD_CMD) }
                GlassActionPill("Esc") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_ESCAPE) }
                GlassActionPill("⌫") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_DELETE) }
                GlassActionPill("↵") { TrackpadSender.sendKeyPress(TrackpadSender.KVK_RETURN) }
            }

            // Translucent Soft Keyboard Bar
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color.White.copy(alpha = 0.07f))
                    .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(16.dp))
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Box(modifier = Modifier.weight(1f)) {
                    if (inputText.isEmpty()) {
                        Text(
                            text = "Type text to send to Mac…",
                            color = Color.White.copy(alpha = 0.42f),
                            fontSize = 13.5.sp
                        )
                    }
                    BasicTextField(
                        value = inputText,
                        onValueChange = { inputText = it },
                        singleLine = true,
                        textStyle = TextStyle(color = Color.White, fontSize = 13.5.sp),
                        cursorBrush = SolidColor(Color(0xFF5EEAD4)),
                        modifier = Modifier.fillMaxWidth()
                    )
                }
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .background(
                            if (inputText.isNotEmpty()) Color(0xFF14B8A6)
                            else Color.White.copy(alpha = 0.10f)
                        )
                        .clickable(enabled = inputText.isNotEmpty()) {
                            TrackpadSender.sendText(inputText)
                            lastGestureLabel = "Typed \"${inputText.take(18)}\""
                            inputText = ""
                        }
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.Send,
                        contentDescription = "Send Text",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp)
                    )
                }
            }
        }
    }

    actionTarget?.let { target ->
        DeckWindowActionDialog(
            app = target,
            onDismiss = { actionTarget = null },
            onAction = { action, label ->
                DeckStore.sendAction(target.bundleId, action)
                lastGestureLabel = "$label · ${target.name}"
                actionTarget = null
            }
        )
    }
}

@Composable
private fun MultiTouchTrackpadSurface(
    threeFingerDragMode: Boolean,
    enableHoldForDeck: Boolean,
    onGestureLabel: (String) -> Unit,
    onHoldForDeckTriggered: () -> Unit,
    modifier: Modifier = Modifier
) {
    val scope = rememberCoroutineScope()
    val haptic = LocalHapticFeedback.current
    var activePoints by remember { mutableStateOf<List<Offset>>(emptyList()) }
    var holdProgress by remember { mutableFloatStateOf(0f) }
    var holdCenter by remember { mutableStateOf<Offset?>(null) }

    Box(
        modifier = modifier
            .clip(RoundedCornerShape(24.dp))
            .background(
                Brush.verticalGradient(
                    listOf(Color(0x2210B981), Color(0x2806191D))
                )
            )
            .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(24.dp))
            .pointerInput(threeFingerDragMode, enableHoldForDeck) {
                awaitPointerEventScope {
                    var maxPointers = 0
                    var totalDistance = 0f
                    var gestureStartTime = 0L
                    var lastSingleTapUpTime = 0L
                    var isTapDragging = false
                    var isThreeFingerDragging = false
                    var multiSwipeTriggered = false
                    var holdTriggered = false
                    var holdJob: Job? = null

                    var accumDx = 0f
                    var accumDy = 0f
                    var prevTwoFingerSpan = 0f
                    var accumPinch = 0f
                    var prevFourFingerSpread = 0f

                    fun cancelHold() {
                        holdJob?.cancel()
                        holdJob = null
                        holdProgress = 0f
                        holdCenter = null
                    }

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
                                holdTriggered = false

                                if (active.size == 1 && (now - lastSingleTapUpTime) in 35L..260L) {
                                    isTapDragging = true
                                    TrackpadSender.sendMouseButton(
                                        TrackpadSender.BUTTON_LEFT,
                                        TrackpadSender.STATE_DOWN
                                    )
                                    onGestureLabel("1F Dragging")
                                } else if (enableHoldForDeck && active.size == 1) {
                                    // Portrait stationary press-and-hold (~480ms) opens Mac Deck overlay
                                    val anchor = active[0].position
                                    cancelHold()
                                    holdJob = scope.launch {
                                        delay(150L)
                                        holdCenter = anchor
                                        val steps = 16
                                        for (step in 1..steps) {
                                            holdProgress = step / steps.toFloat()
                                            delay(20L)
                                        }
                                        holdTriggered = true
                                        holdProgress = 0f
                                        holdCenter = null
                                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                        onHoldForDeckTriggered()
                                    }
                                }
                            }

                            if (active.size > maxPointers) {
                                maxPointers = active.size
                                if (maxPointers > 1) {
                                    cancelHold()
                                    if (isTapDragging) {
                                        isTapDragging = false
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_LEFT,
                                            TrackpadSender.STATE_UP
                                        )
                                    }
                                }
                            }

                            if (holdTriggered) {
                                active.forEach { it.consume() }
                                continue
                            }

                            when (active.size) {
                                1 -> {
                                    val c = active[0]
                                    val dx = c.position.x - c.previousPosition.x
                                    val dy = c.position.y - c.previousPosition.y
                                    totalDistance += abs(dx) + abs(dy)
                                    if (totalDistance > 16f) {
                                        cancelHold()
                                    }
                                    if (abs(dx) > 0.35f || abs(dy) > 0.35f) {
                                        TrackpadSender.sendMouseMove(dx.roundToInt(), dy.roundToInt())
                                        if (!isTapDragging) onGestureLabel("1F Pointer")
                                    }
                                    c.consume()
                                }

                                2 -> {
                                    val p0 = active[0]
                                    val p1 = active[1]
                                    val dx = ((p0.position.x - p0.previousPosition.x) + (p1.position.x - p1.previousPosition.x)) * 0.5f
                                    val dy = ((p0.position.y - p0.previousPosition.y) + (p1.position.y - p1.previousPosition.y)) * 0.5f
                                    totalDistance += abs(dx) + abs(dy)

                                    val span = hypot(p0.position.x - p1.position.x, p0.position.y - p1.position.y)
                                    if (prevTwoFingerSpan > 0f) {
                                        val deltaSpan = span - prevTwoFingerSpan
                                        accumPinch += deltaSpan
                                        if (accumPinch > 95f) {
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_IN)
                                            onGestureLabel("2F Pinch Zoom In (⌘+)")
                                            accumPinch = 0f
                                        } else if (accumPinch < -95f) {
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_OUT)
                                            onGestureLabel("2F Pinch Zoom Out (⌘-)")
                                            accumPinch = 0f
                                        } else if (abs(deltaSpan) < 8f && (abs(dx) > 0.5f || abs(dy) > 0.5f)) {
                                            TrackpadSender.sendScroll((dx * 2.2f).roundToInt(), (dy * 2.2f).roundToInt())
                                            onGestureLabel("2F Scroll")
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
                                            onGestureLabel("3F Window Drag")
                                        }
                                    } else if (!multiSwipeTriggered) {
                                        accumDx += dx
                                        accumDy += dy
                                        val threshold = 110f
                                        if (abs(accumDy) > threshold && abs(accumDy) > abs(accumDx)) {
                                            multiSwipeTriggered = true
                                            if (accumDy < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                                onGestureLabel("3F Up → Mission Control")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                onGestureLabel("3F Down → App Exposé")
                                            }
                                        } else if (abs(accumDx) > threshold && abs(accumDx) > abs(accumDy)) {
                                            multiSwipeTriggered = true
                                            if (accumDx < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                                onGestureLabel("3F Left → Next Space")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                                onGestureLabel("3F Right → Previous Space")
                                            }
                                        }
                                    }
                                    active.forEach { it.consume() }
                                }

                                else -> {
                                    val cx = active.map { it.position.x }.average().toFloat()
                                    val cy = active.map { it.position.y }.average().toFloat()
                                    val avgSpread = active.map { hypot(it.position.x - cx, it.position.y - cy) }.average().toFloat()
                                    if (prevFourFingerSpread > 0f && !multiSwipeTriggered) {
                                        val delta = avgSpread - prevFourFingerSpread
                                        if (delta > 60f) {
                                            multiSwipeTriggered = true
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_SHOW_DESKTOP)
                                            onGestureLabel("4F Spread → Show Desktop")
                                        } else if (delta < -60f) {
                                            multiSwipeTriggered = true
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_LAUNCHPAD)
                                            onGestureLabel("4F Pinch → Spotlight")
                                        }
                                    } else if (prevFourFingerSpread == 0f) {
                                        prevFourFingerSpread = avgSpread
                                    }
                                    active.forEach { it.consume() }
                                }
                            }
                        } else if (maxPointers > 0) {
                            cancelHold()
                            val elapsed = System.currentTimeMillis() - gestureStartTime
                            if (holdTriggered) {
                                holdTriggered = false
                            } else if (isTapDragging) {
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
                                            onGestureLabel("Double Click")
                                            lastSingleTapUpTime = 0L
                                        } else {
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_LEFT,
                                                TrackpadSender.STATE_CLICK
                                            )
                                            onGestureLabel("Left Click")
                                            lastSingleTapUpTime = now
                                        }
                                    }
                                    2 -> {
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_RIGHT,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        onGestureLabel("2F Tap → Right Click")
                                    }
                                    3 -> {
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_MIDDLE,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        onGestureLabel("3F Tap → Middle Click")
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
        Canvas(modifier = Modifier.fillMaxSize()) {
            val step = 28.dp.toPx()
            val dotColor = Color(0x1EFFFFFF)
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
                drawCircle(color = Color(0x3814B8A6), radius = 44f, center = pt)
                drawCircle(
                    color = Color(0xFF5EEAD4),
                    radius = 28f,
                    center = pt,
                    style = Stroke(width = 3f)
                )
            }

            val ringCenter = holdCenter
            if (ringCenter != null && holdProgress > 0f) {
                val radius = 58f
                drawArc(
                    color = Color(0xFFFBBF24),
                    startAngle = -90f,
                    sweepAngle = 360f * holdProgress,
                    useCenter = false,
                    topLeft = Offset(ringCenter.x - radius, ringCenter.y - radius),
                    size = Size(radius * 2f, radius * 2f),
                    style = Stroke(width = 5f, cap = StrokeCap.Round)
                )
            }
        }

        if (activePoints.isEmpty()) {
            Surface(
                color = Color(0x55081018),
                shape = CircleShape,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 12.dp)
            ) {
                Text(
                    text = if (enableHoldForDeck) {
                        "Hold pad for Deck · 2F Scroll/Pinch · 3F Spaces · 4F Desktop"
                    } else {
                        "1F Move/Tap · 2F Scroll/Pinch · 3F Spaces · 4F Desktop"
                    },
                    style = MaterialTheme.typography.labelSmall,
                    color = Color.White.copy(alpha = 0.68f),
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                )
            }
        }
    }
}

@Composable
private fun GlassActionPill(
    label: String,
    selected: Boolean = false,
    icon: androidx.compose.ui.graphics.vector.ImageVector? = null,
    onClick: () -> Unit
) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        modifier = Modifier
            .clip(CircleShape)
            .background(
                if (selected) Color(0x3314B8A6) else Color.White.copy(alpha = 0.08f)
            )
            .border(
                width = 1.dp,
                color = if (selected) Color(0xFF5EEAD4) else Color.White.copy(alpha = 0.14f),
                shape = CircleShape
            )
            .clickable(onClick = onClick)
            .padding(horizontal = 11.dp, vertical = 6.dp)
    ) {
        if (icon != null) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.85f),
                modifier = Modifier.size(14.dp)
            )
        }
        Text(
            text = label,
            color = if (selected) Color(0xFF5EEAD4) else Color.White.copy(alpha = 0.88f),
            fontSize = 11.5.sp,
            fontWeight = FontWeight.Medium
        )
    }
}

@Composable
private fun TrackpadButton(
    label: String,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .height(40.dp)
            .clip(RoundedCornerShape(14.dp))
            .background(Color.White.copy(alpha = 0.08f))
            .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(14.dp))
            .clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            color = Color.White.copy(alpha = 0.9f),
            fontSize = 12.5.sp,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
private fun TrackpadIconButton(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    contentDescription: String,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(width = 46.dp, height = 40.dp)
            .clip(RoundedCornerShape(14.dp))
            .background(Color.White.copy(alpha = 0.08f))
            .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(14.dp))
            .clickable(onClick = onClick)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = Color.White.copy(alpha = 0.88f),
            modifier = Modifier.size(18.dp)
        )
    }
}
