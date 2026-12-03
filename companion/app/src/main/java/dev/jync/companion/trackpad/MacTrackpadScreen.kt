package dev.jync.companion.trackpad

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.os.BatteryManager
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.displayCutout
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
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Battery2Bar
import androidx.compose.material.icons.rounded.Battery4Bar
import androidx.compose.material.icons.rounded.Battery6Bar
import androidx.compose.material.icons.rounded.BatteryAlert
import androidx.compose.material.icons.rounded.BatteryChargingFull
import androidx.compose.material.icons.rounded.BatteryFull
import androidx.compose.material.icons.rounded.ChevronLeft
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CloseFullscreen
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.Swipe
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.ViewCarousel
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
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
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.jync.companion.connection.LanDirectClient
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.deck.DeckApp
import dev.jync.companion.deck.DeckEmptyState
import dev.jync.companion.deck.DeckIconGrid
import dev.jync.companion.deck.DeckStateLegend
import dev.jync.companion.deck.DeckStore
import dev.jync.companion.deck.DeckWindowActionDialog
import dev.jync.companion.deck.DeckWindowPickerDialog
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

private enum class ThreeFingerMode(val label: String) {
    OFF("3F Off"),        // Safe default: avoids Android's OS 3-finger screenshot gesture
    DRAG("3F Drag"),      // Opt-in if 3-finger screenshot is disabled in Android Settings
    SPACES("3F Spaces")
}

/**
 * Apple Magic Trackpad wireless surface with tactile haptics, Android-screenshot-safe
 * Spaces/Mission Control Gesture Bar + 4-finger gestures, and integrated Mac Deck:
 * - Portrait mode: stationary single-finger press-and-hold (~480ms) reveals the 3-column Deck overlay.
 * - Landscape mode: 70% Trackpad (left) + 30% scrollable 3-per-row Deck grid (right).
 */
@Composable
fun MacTrackpadScreen(modifier: Modifier = Modifier) {
    val configuration = LocalConfiguration.current
    val isLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
    val context = LocalContext.current
    val haptics = remember(context) { TrackpadHaptics(context) }

    val isConnected by MuxServer.isConnected.collectAsState()
    val lanRttMs by LanDirectClient.lanRttMs.collectAsState()
    val deckApps by DeckStore.apps.collectAsState()

    val pingAccent by animateColorAsState(
        targetValue = pingHealthColor(isConnected, lanRttMs),
        animationSpec = tween(700),
        label = "padPingAccent"
    )
    val pingSurfaceTop by animateColorAsState(
        targetValue = pingHealthSurfaceTop(isConnected, lanRttMs),
        animationSpec = tween(700),
        label = "padSurfTop"
    )
    val pingSurfaceBottom by animateColorAsState(
        targetValue = pingHealthSurfaceBottom(isConnected, lanRttMs),
        animationSpec = tween(700),
        label = "padSurfBottom"
    )

    var inputText by remember { mutableStateOf("") }
    var lastGestureLabel by remember { mutableStateOf("1F Move/Drag · 2F Scroll/Pinch · Top Bar = Spaces") }
    var threeFingerMode by remember { mutableStateOf(ThreeFingerMode.OFF) }
    var showPortraitDeckOverlay by remember { mutableStateOf(false) }
    var isDeckExpanded by rememberSaveable { mutableStateOf(false) }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }
    var windowPickerBundleId by remember { mutableStateOf<String?>(null) }

    fun setGestureLabelIfChanged(label: String) {
        if (lastGestureLabel != label) lastGestureLabel = label
    }

    fun cycleThreeFingerMode() {
        haptics.click()
        threeFingerMode = when (threeFingerMode) {
            ThreeFingerMode.OFF -> ThreeFingerMode.DRAG
            ThreeFingerMode.DRAG -> ThreeFingerMode.SPACES
            ThreeFingerMode.SPACES -> ThreeFingerMode.OFF
        }
        lastGestureLabel = when (threeFingerMode) {
            ThreeFingerMode.OFF -> "3F disabled (avoids Android screenshot)"
            ThreeFingerMode.DRAG -> "3F Window Drag enabled"
            ThreeFingerMode.SPACES -> "3F Spaces enabled (disable Android 3F screenshot)"
        }
    }

    if (isLandscape) {
        val battery = rememberBatteryTelemetry()
        val density = LocalDensity.current
        val layoutDirection = LocalLayoutDirection.current
        val cutoutInsets = WindowInsets.displayCutout
        val leftCutoutDp = with(density) { cutoutInsets.getLeft(density, layoutDirection).toDp() }
        val rightCutoutDp = with(density) { cutoutInsets.getRight(density, layoutDirection).toDp() }
        val hasLeftCutout = leftCutoutDp >= 12.dp
        val hasRightCutout = !hasLeftCutout && rightCutoutDp >= 12.dp

        // Landscape Mode: Smoothly toggles between 70% Trackpad / 30% Deck <-> 10% Strip / 90% Expanded Deck
        val deckWeight by animateFloatAsState(
            targetValue = if (isDeckExpanded) 0.90f else 0.30f,
            animationSpec = spring(stiffness = Spring.StiffnessMediumLow, dampingRatio = 0.84f),
            label = "landscapeDeckWeight"
        )
        val padWeight = (1f - deckWeight).coerceAtLeast(0.10f)

        Row(
            modifier = modifier
                .fillMaxSize()
                .padding(
                    start = if (hasLeftCutout) 4.dp else 8.dp,
                    end = if (hasRightCutout) 4.dp else 8.dp,
                    top = 6.dp,
                    bottom = 6.dp
                ),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            if (hasLeftCutout) {
                CutoutBatteryStrip(
                    battery = battery,
                    stripWidth = leftCutoutDp.coerceAtLeast(38.dp)
                )
            }

            if (isDeckExpanded) {
                // Collapsed 10% Trackpad return strip — tap or swipe right to return to 70/30!
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center,
                    modifier = Modifier
                        .weight(padWeight)
                        .fillMaxHeight()
                        .clip(RoundedCornerShape(20.dp))
                        .background(Brush.verticalGradient(listOf(pingSurfaceTop, pingSurfaceBottom)))
                        .border(1.dp, pingAccent.copy(alpha = 0.35f), RoundedCornerShape(20.dp))
                        .clickable {
                            haptics.click()
                            isDeckExpanded = false
                        }
                        .pointerInput(Unit) {
                            detectHorizontalDragGestures { _, dragAmount ->
                                if (dragAmount > 24f) {
                                    haptics.gestureConfirm()
                                    isDeckExpanded = false
                                }
                            }
                        }
                        .padding(vertical = 12.dp, horizontal = 4.dp)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.TouchApp,
                        contentDescription = "Back to Trackpad",
                        tint = pingAccent,
                        modifier = Modifier.size(22.dp)
                    )
                    Spacer(modifier = Modifier.height(8.dp))
                    Icon(
                        imageVector = Icons.Rounded.ChevronRight,
                        contentDescription = "Collapse Deck to 30%",
                        tint = Color.White.copy(alpha = 0.85f),
                        modifier = Modifier.size(22.dp)
                    )
                    Spacer(modifier = Modifier.height(6.dp))
                    Text(
                        text = "70%",
                        color = Color.White.copy(alpha = 0.65f),
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold
                    )
                    if (!hasLeftCutout && !hasRightCutout) {
                        Spacer(modifier = Modifier.height(14.dp))
                        Icon(
                            imageVector = batteryIconFor(battery),
                            contentDescription = battery.stateLabel,
                            tint = batteryAccentFor(battery),
                            modifier = Modifier.size(16.dp)
                        )
                        Text(
                            text = "${battery.percent}%",
                            color = batteryAccentFor(battery),
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
            } else {
                // 70% Trackpad side (no title, bigger Spaces strip, ping-health animated surface)
                Column(
                    modifier = Modifier
                        .weight(padWeight)
                        .fillMaxHeight(),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    SpacesGestureStrip(
                        haptics = haptics,
                        heightDp = 52,
                        accentColor = pingAccent,
                        statusBadge = lastGestureLabel,
                        pingLabel = pingStatusLabel(isConnected, lanRttMs),
                        onGestureLabel = ::setGestureLabelIfChanged
                    )

                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .weight(1f)
                    ) {
                        MultiTouchTrackpadSurface(
                            threeFingerMode = threeFingerMode,
                            enableHoldForDeck = false,
                            haptics = haptics,
                            accentColor = pingAccent,
                            surfaceTop = pingSurfaceTop,
                            surfaceBottom = pingSurfaceBottom,
                            onGestureLabel = ::setGestureLabelIfChanged,
                            onHoldForDeckTriggered = {},
                            modifier = Modifier.fillMaxSize()
                        )

                        // Fallback battery pill when device has no landscape display cutout
                        if (!hasLeftCutout && !hasRightCutout) {
                            BatteryHealthPill(
                                battery = battery,
                                modifier = Modifier
                                    .align(Alignment.BottomStart)
                                    .padding(10.dp)
                            )
                        }

                        // Unobtrusive bottom-right quick click/mode pills inside the pad corner
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier
                                .align(Alignment.BottomEnd)
                                .padding(10.dp)
                        ) {
                            GlassActionPill(
                                label = threeFingerMode.label,
                                selected = threeFingerMode != ThreeFingerMode.OFF,
                                onClick = ::cycleThreeFingerMode
                            )
                            GlassActionPill(
                                label = "Left",
                                onClick = {
                                    haptics.click()
                                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                                    setGestureLabelIfChanged("Left Click")
                                }
                            )
                            GlassActionPill(
                                label = "Right",
                                onClick = {
                                    haptics.click()
                                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                                    setGestureLabelIfChanged("Right Click")
                                }
                            )
                        }
                    }
                }
            }

            // Expandable 30% <-> 90% Right-Hand Scrollable Smart Deck Rail
            Column(
                modifier = Modifier
                    .weight(deckWeight)
                    .fillMaxHeight()
                    .clip(RoundedCornerShape(20.dp))
                    .background(Color.White.copy(alpha = 0.06f))
                    .border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(20.dp))
                    .padding(horizontal = if (isDeckExpanded) 14.dp else 8.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(26.dp)
                                .clip(CircleShape)
                                .background(Color.White.copy(alpha = 0.12f))
                                .border(1.dp, Color.White.copy(alpha = 0.20f), CircleShape)
                                .clickable {
                                    haptics.gestureConfirm()
                                    isDeckExpanded = !isDeckExpanded
                                }
                        ) {
                            Icon(
                                imageVector = if (isDeckExpanded) Icons.Rounded.CloseFullscreen else Icons.Rounded.OpenInFull,
                                contentDescription = if (isDeckExpanded) "Shrink Deck to 30%" else "Expand Deck to 90%",
                                tint = Color.White,
                                modifier = Modifier.size(14.dp)
                            )
                        }
                        Text(
                            text = if (isDeckExpanded) "Mac Deck · 90%" else "Deck",
                            color = Color.White,
                            fontSize = if (isDeckExpanded) 15.sp else 13.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }

                    DeckStateLegend(compact = !isDeckExpanded)
                }

                if (deckApps.isEmpty()) {
                    DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
                } else {
                    DeckIconGrid(
                        apps = deckApps,
                        compact = !isDeckExpanded,
                        columns = if (isDeckExpanded) 6 else 3,
                        haptics = haptics,
                        onSmartTap = { app ->
                            if (app.windows.size > 1) {
                                windowPickerBundleId = app.bundleId
                            } else {
                                lastGestureLabel = DeckStore.performSmartTap(app)
                            }
                        },
                        onSwipeDown = { app ->
                            val msg = DeckStore.performSwipeDownMinimize(app)
                            if (msg.isNotEmpty()) lastGestureLabel = msg
                        },
                        onSwipeUp = { app ->
                            lastGestureLabel = DeckStore.performSwipeUpFullscreen(app)
                        },
                        onSwipeLeft = { app ->
                            val msg = DeckStore.performSwipeLeftDisplay(app)
                            if (msg.isNotEmpty()) lastGestureLabel = msg
                        },
                        onSwipeRight = { app ->
                            val msg = DeckStore.performSwipeRightDisplay(app)
                            if (msg.isNotEmpty()) lastGestureLabel = msg
                        },
                        onLongPress = { app ->
                            if (app.windows.size > 1) windowPickerBundleId = app.bundleId
                            else if (app.isRunning) actionTarget = app
                            else lastGestureLabel = DeckStore.performSmartTap(app)
                        },
                        modifier = Modifier.weight(1f)
                    )
                }
            }

            if (hasRightCutout) {
                CutoutBatteryStrip(
                    battery = battery,
                    stripWidth = rightCutoutDp.coerceAtLeast(38.dp)
                )
            }
        }
    } else {
        // Portrait Mode: Large Multi-Touch Trackpad with Press-and-Hold Deck Overlay
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(9.dp)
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
                        text = "${pingStatusLabel(isConnected, lanRttMs)} · $lastGestureLabel",
                        color = pingAccent,
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    GlassActionPill(
                        label = "Deck",
                        selected = showPortraitDeckOverlay,
                        onClick = {
                            haptics.click()
                            showPortraitDeckOverlay = !showPortraitDeckOverlay
                        }
                    )
                    GlassActionPill(
                        label = threeFingerMode.label,
                        selected = threeFingerMode != ThreeFingerMode.OFF,
                        onClick = ::cycleThreeFingerMode
                    )
                }
            }

            // Conflict-free 1-finger Spaces & Mission Control Gesture Strip (never triggers 3F screenshot!)
            SpacesGestureStrip(
                haptics = haptics,
                heightDp = 40,
                accentColor = pingAccent,
                statusBadge = null,
                pingLabel = pingStatusLabel(isConnected, lanRttMs),
                onGestureLabel = ::setGestureLabelIfChanged
            )

            // Trackpad + Press-and-Hold Frosted Deck Overlay
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
            ) {
                MultiTouchTrackpadSurface(
                    threeFingerMode = threeFingerMode,
                    enableHoldForDeck = !showPortraitDeckOverlay,
                    haptics = haptics,
                    accentColor = pingAccent,
                    surfaceTop = pingSurfaceTop,
                    surfaceBottom = pingSurfaceBottom,
                    onGestureLabel = ::setGestureLabelIfChanged,
                    onHoldForDeckTriggered = {
                        showPortraitDeckOverlay = true
                        setGestureLabelIfChanged("Deck opened (hold pad)")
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
                                onClick = {
                                    haptics.click()
                                    showPortraitDeckOverlay = false
                                },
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
                                haptics = haptics,
                                onSmartTap = { app ->
                                    if (app.windows.size > 1) {
                                        windowPickerBundleId = app.bundleId
                                    } else {
                                        lastGestureLabel = DeckStore.performSmartTap(app)
                                    }
                                },
                                onSwipeDown = { app ->
                                    val msg = DeckStore.performSwipeDownMinimize(app)
                                    if (msg.isNotEmpty()) lastGestureLabel = msg
                                },
                                onSwipeUp = { app ->
                                    lastGestureLabel = DeckStore.performSwipeUpFullscreen(app)
                                },
                                onSwipeLeft = { app ->
                                    val msg = DeckStore.performSwipeLeftDisplay(app)
                                    if (msg.isNotEmpty()) lastGestureLabel = msg
                                },
                                onSwipeRight = { app ->
                                    val msg = DeckStore.performSwipeRightDisplay(app)
                                    if (msg.isNotEmpty()) lastGestureLabel = msg
                                },
                                onLongPress = { app ->
                                    if (app.windows.size > 1) windowPickerBundleId = app.bundleId
                                    else if (app.isRunning) actionTarget = app
                                    else lastGestureLabel = DeckStore.performSmartTap(app)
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
                    haptics.click()
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Left Click"
                }
                TrackpadButton(
                    label = "Right Click",
                    modifier = Modifier.weight(1f)
                ) {
                    haptics.click()
                    TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_RIGHT, TrackpadSender.STATE_CLICK)
                    lastGestureLabel = "Right Click"
                }
                TrackpadIconButton(icon = Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Back") {
                    haptics.click()
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_BACK)
                    lastGestureLabel = "Back (⌘[)"
                }
                TrackpadIconButton(icon = Icons.AutoMirrored.Rounded.ArrowForward, contentDescription = "Forward") {
                    haptics.click()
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
                    haptics.gestureConfirm()
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                    lastGestureLabel = "Mission Control"
                }
                GlassActionPill("⌘ Space") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_SPACE, TrackpadSender.MOD_CMD)
                }
                GlassActionPill("⌘ Tab") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_TAB, TrackpadSender.MOD_CMD)
                }
                GlassActionPill("⌘ C") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_C, TrackpadSender.MOD_CMD)
                }
                GlassActionPill("⌘ V") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_V, TrackpadSender.MOD_CMD)
                }
                GlassActionPill("⌘ Z") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_Z, TrackpadSender.MOD_CMD)
                }
                GlassActionPill("Esc") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_ESCAPE)
                }
                GlassActionPill("⌫") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_DELETE)
                }
                GlassActionPill("↵") {
                    haptics.click()
                    TrackpadSender.sendKeyPress(TrackpadSender.KVK_RETURN)
                }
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
                            haptics.click()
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

    windowPickerBundleId?.let { bundleId ->
        DeckWindowPickerDialog(
            bundleId = bundleId,
            haptics = haptics,
            onDismiss = { windowPickerBundleId = null },
            onStatus = { setGestureLabelIfChanged(it) }
        )
    }

    actionTarget?.let { target ->
        DeckWindowActionDialog(
            app = target,
            onDismiss = { actionTarget = null },
            onAction = { action, label ->
                haptics.click()
                DeckStore.sendAction(target.bundleId, action)
                lastGestureLabel = "$label · ${target.name}"
                actionTarget = null
            }
        )
    }
}

/**
 * 1-finger macOS Spaces / Mission Control / App Exposé Gesture Strip.
 * Gives full Magic Trackpad Space switching without ever colliding with Android's OS 3-finger screenshot!
 */
@Composable
private fun SpacesGestureStrip(
    haptics: TrackpadHaptics,
    heightDp: Int,
    accentColor: Color,
    statusBadge: String?,
    pingLabel: String,
    onGestureLabel: (String) -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .fillMaxWidth()
            .height(heightDp.dp)
            .clip(RoundedCornerShape(16.dp))
            .background(
                Brush.horizontalGradient(
                    listOf(
                        accentColor.copy(alpha = 0.16f),
                        accentColor.copy(alpha = 0.10f),
                        accentColor.copy(alpha = 0.16f)
                    )
                )
            )
            .border(1.dp, accentColor.copy(alpha = 0.34f), RoundedCornerShape(16.dp))
            .systemGestureExclusion()
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    var startPos = Offset.Zero
                    var triggered = false
                    var tracking = false

                    while (true) {
                        val event = awaitPointerEvent()
                        val active = event.changes.filter { it.pressed }

                        if (active.isNotEmpty()) {
                            val pt = active[0]
                            if (!tracking) {
                                tracking = true
                                triggered = false
                                startPos = pt.position
                                haptics.touchDown()
                            } else if (!triggered) {
                                val dx = pt.position.x - startPos.x
                                val dy = pt.position.y - startPos.y
                                val hThreshold = 68f
                                val vThreshold = 26f

                                if (abs(dx) > hThreshold && abs(dx) > abs(dy)) {
                                    triggered = true
                                    haptics.gestureConfirm()
                                    if (dx < 0) {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                        onGestureLabel("Next Space →")
                                    } else {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                        onGestureLabel("← Previous Space")
                                    }
                                } else if (abs(dy) > vThreshold && abs(dy) > abs(dx)) {
                                    triggered = true
                                    haptics.gestureConfirm()
                                    if (dy < 0) {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                        onGestureLabel("Mission Control")
                                    } else {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                        onGestureLabel("App Exposé")
                                    }
                                }
                            }
                            active.forEach { it.consume() }
                        } else if (tracking) {
                            if (!triggered) {
                                haptics.gestureConfirm()
                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                onGestureLabel("Mission Control")
                            }
                            tracking = false
                            triggered = false
                        }
                    }
                }
            }
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
            modifier = Modifier.padding(horizontal = 12.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.Swipe,
                    contentDescription = null,
                    tint = accentColor,
                    modifier = Modifier.size(if (heightDp >= 48) 17.dp else 15.dp)
                )
                Text(
                    text = "◀ ▶ Spaces   ·   ▲ / Tap Mission Control   ·   ▼ Exposé",
                    color = Color.White.copy(alpha = 0.88f),
                    fontSize = if (heightDp >= 48) 12.5.sp else 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1
                )
            }
            if (!statusBadge.isNullOrBlank() && heightDp >= 48) {
                Text(
                    text = "$pingLabel  ·  $statusBadge",
                    color = accentColor.copy(alpha = 0.90f),
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

@Composable
private fun MultiTouchTrackpadSurface(
    threeFingerMode: ThreeFingerMode,
    enableHoldForDeck: Boolean,
    haptics: TrackpadHaptics,
    accentColor: Color,
    surfaceTop: Color,
    surfaceBottom: Color,
    onGestureLabel: (String) -> Unit,
    onHoldForDeckTriggered: () -> Unit,
    modifier: Modifier = Modifier
) {
    val scope = rememberCoroutineScope()
    val activePointsState = remember { mutableStateOf<List<Offset>>(emptyList()) }
    val holdProgressState = remember { mutableFloatStateOf(0f) }
    val holdCenterState = remember { mutableStateOf<Offset?>(null) }
    var hasActiveTouch by remember { mutableStateOf(false) }

    Box(
        modifier = modifier
            .clip(RoundedCornerShape(24.dp))
            .background(
                Brush.verticalGradient(
                    listOf(surfaceTop, surfaceBottom)
                )
            )
            .border(1.dp, accentColor.copy(alpha = 0.28f), RoundedCornerShape(24.dp))
            .systemGestureExclusion()
            .pointerInput(threeFingerMode, enableHoldForDeck) {
                awaitPointerEventScope {
                    var maxPointers = 0
                    var totalDistance = 0f
                    var dragHapticAccum = 0f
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
                    var fourFingerAccumDx = 0f
                    var fourFingerAccumDy = 0f

                    fun cancelHold() {
                        holdJob?.cancel()
                        holdJob = null
                        holdProgressState.floatValue = 0f
                        holdCenterState.value = null
                    }

                    while (true) {
                        val event = awaitPointerEvent()
                        val active = event.changes.filter { it.pressed }
                        val touching = active.isNotEmpty()
                        if (touching != hasActiveTouch) {
                            hasActiveTouch = touching
                        }
                        activePointsState.value = if (touching) active.map { it.position } else emptyList()

                        if (active.isNotEmpty()) {
                            val now = System.currentTimeMillis()
                            if (maxPointers == 0) {
                                gestureStartTime = now
                                totalDistance = 0f
                                dragHapticAccum = 0f
                                accumDx = 0f
                                accumDy = 0f
                                prevTwoFingerSpan = 0f
                                accumPinch = 0f
                                prevFourFingerSpread = 0f
                                fourFingerAccumDx = 0f
                                fourFingerAccumDy = 0f
                                multiSwipeTriggered = false
                                holdTriggered = false

                                if (active.size == 1 && (now - lastSingleTapUpTime) in 35L..260L) {
                                    isTapDragging = true
                                    haptics.dragStart()
                                    TrackpadSender.sendMouseButton(
                                        TrackpadSender.BUTTON_LEFT,
                                        TrackpadSender.STATE_DOWN
                                    )
                                    onGestureLabel("1F Dragging")
                                } else {
                                    haptics.touchDown()
                                    if (enableHoldForDeck && active.size == 1) {
                                        // Portrait stationary press-and-hold (~480ms) opens Mac Deck overlay
                                        val anchor = active[0].position
                                        cancelHold()
                                        holdJob = scope.launch {
                                            delay(150L)
                                            holdCenterState.value = anchor
                                            val steps = 16
                                            for (step in 1..steps) {
                                                holdProgressState.floatValue = step / steps.toFloat()
                                                delay(20L)
                                            }
                                            holdTriggered = true
                                            holdProgressState.floatValue = 0f
                                            holdCenterState.value = null
                                            haptics.gestureConfirm()
                                            onHoldForDeckTriggered()
                                        }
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
                                        haptics.dragRelease()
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
                                    val stepDist = hypot(dx, dy)
                                    totalDistance += stepDist
                                    dragHapticAccum += stepDist
                                    if (totalDistance > 16f) {
                                        cancelHold()
                                    }
                                    if (abs(dx) > 0.15f || abs(dy) > 0.15f) {
                                        TrackpadSender.sendMouseMoveFloat(dx, dy)
                                        val tickThreshold = if (isTapDragging) 38f else 64f
                                        if (dragHapticAccum >= tickThreshold) {
                                            dragHapticAccum = 0f
                                            haptics.dragTick(heavy = isTapDragging)
                                        }
                                        if (!isTapDragging) onGestureLabel("1F Pointer")
                                    }
                                    c.consume()
                                }

                                2 -> {
                                    val p0 = active[0]
                                    val p1 = active[1]
                                    val dx = ((p0.position.x - p0.previousPosition.x) + (p1.position.x - p1.previousPosition.x)) * 0.5f
                                    val dy = ((p0.position.y - p0.previousPosition.y) + (p1.position.y - p1.previousPosition.y)) * 0.5f
                                    val stepDist = hypot(dx, dy)
                                    totalDistance += stepDist
                                    dragHapticAccum += stepDist

                                    val span = hypot(p0.position.x - p1.position.x, p0.position.y - p1.position.y)
                                    if (prevTwoFingerSpan > 0f) {
                                        val deltaSpan = span - prevTwoFingerSpan
                                        accumPinch += deltaSpan
                                        if (accumPinch > 95f) {
                                            haptics.gestureConfirm()
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_IN)
                                            onGestureLabel("2F Pinch Zoom In (⌘+)")
                                            accumPinch = 0f
                                        } else if (accumPinch < -95f) {
                                            haptics.gestureConfirm()
                                            TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_OUT)
                                            onGestureLabel("2F Pinch Zoom Out (⌘-)")
                                            accumPinch = 0f
                                        } else if (abs(deltaSpan) < 8f && (abs(dx) > 0.2f || abs(dy) > 0.2f)) {
                                            TrackpadSender.sendScrollFloat(dx * 2.2f, dy * 2.2f)
                                            if (dragHapticAccum >= 48f) {
                                                dragHapticAccum = 0f
                                                haptics.dragTick(heavy = false)
                                            }
                                            onGestureLabel("2F Scroll")
                                        }
                                    }
                                    prevTwoFingerSpan = span
                                    active.forEach { it.consume() }
                                }

                                3 -> {
                                    // Respect opt-in 3F mode so Android's OS 3-finger screenshot isn't encouraged/triggered.
                                    if (threeFingerMode == ThreeFingerMode.OFF) {
                                        active.forEach { it.consume() }
                                        continue
                                    }

                                    val dx = active.map { it.position.x - it.previousPosition.x }.average().toFloat()
                                    val dy = active.map { it.position.y - it.previousPosition.y }.average().toFloat()
                                    val stepDist = hypot(dx, dy)
                                    totalDistance += stepDist
                                    dragHapticAccum += stepDist

                                    if (threeFingerMode == ThreeFingerMode.DRAG) {
                                        if (!isThreeFingerDragging) {
                                            isThreeFingerDragging = true
                                            haptics.dragStart()
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_LEFT,
                                                TrackpadSender.STATE_DOWN
                                            )
                                        }
                                        if (abs(dx) > 0.4f || abs(dy) > 0.4f) {
                                            TrackpadSender.sendMouseMove(dx.roundToInt(), dy.roundToInt())
                                            if (dragHapticAccum >= 34f) {
                                                dragHapticAccum = 0f
                                                haptics.dragTick(heavy = true)
                                            }
                                            onGestureLabel("3F Window Drag")
                                        }
                                    } else if (!multiSwipeTriggered) {
                                        accumDx += dx
                                        accumDy += dy
                                        val threshold = 110f
                                        if (abs(accumDy) > threshold && abs(accumDy) > abs(accumDx)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
                                            if (accumDy < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                                onGestureLabel("3F Up → Mission Control")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                onGestureLabel("3F Down → App Exposé")
                                            }
                                        } else if (abs(accumDx) > threshold && abs(accumDx) > abs(accumDy)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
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
                                    // 4+ fingers (conflict-free with Android's 3-finger screenshot!):
                                    // Swipe Up/Down = Mission Control / Exposé; Left/Right = Spaces; Pinch/Spread = Spotlight / Desktop
                                    val dx = active.map { it.position.x - it.previousPosition.x }.average().toFloat()
                                    val dy = active.map { it.position.y - it.previousPosition.y }.average().toFloat()
                                    val cx = active.map { it.position.x }.average().toFloat()
                                    val cy = active.map { it.position.y }.average().toFloat()
                                    val avgSpread = active.map { hypot(it.position.x - cx, it.position.y - cy) }.average().toFloat()

                                    if (!multiSwipeTriggered) {
                                        fourFingerAccumDx += dx
                                        fourFingerAccumDy += dy

                                        if (prevFourFingerSpread > 0f) {
                                            val deltaSpread = avgSpread - prevFourFingerSpread
                                            if (deltaSpread > 65f) {
                                                multiSwipeTriggered = true
                                                haptics.gestureConfirm()
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SHOW_DESKTOP)
                                                onGestureLabel("4F Spread → Show Desktop")
                                            } else if (deltaSpread < -65f) {
                                                multiSwipeTriggered = true
                                                haptics.gestureConfirm()
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_LAUNCHPAD)
                                                onGestureLabel("4F Pinch → Spotlight")
                                            }
                                        } else {
                                            prevFourFingerSpread = avgSpread
                                        }

                                        val swipeThreshold = 105f
                                        if (!multiSwipeTriggered && abs(fourFingerAccumDy) > swipeThreshold && abs(fourFingerAccumDy) > abs(fourFingerAccumDx)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
                                            if (fourFingerAccumDy < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                                onGestureLabel("4F Up → Mission Control")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                onGestureLabel("4F Down → App Exposé")
                                            }
                                        } else if (!multiSwipeTriggered && abs(fourFingerAccumDx) > swipeThreshold && abs(fourFingerAccumDx) > abs(fourFingerAccumDy)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
                                            if (fourFingerAccumDx < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                                onGestureLabel("4F Left → Next Space")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                                onGestureLabel("4F Right → Previous Space")
                                            }
                                        }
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
                                haptics.dragRelease()
                                isTapDragging = false
                                lastSingleTapUpTime = 0L
                            } else if (isThreeFingerDragging) {
                                TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_UP)
                                haptics.dragRelease()
                                isThreeFingerDragging = false
                            } else if (elapsed < 260L && totalDistance < 26f) {
                                when (maxPointers) {
                                    1 -> {
                                        val now = System.currentTimeMillis()
                                        if (now - lastSingleTapUpTime in 30L..290L) {
                                            haptics.gestureConfirm()
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_LEFT,
                                                TrackpadSender.STATE_DOUBLE_CLICK
                                            )
                                            onGestureLabel("Double Click")
                                            lastSingleTapUpTime = 0L
                                        } else {
                                            haptics.click()
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_LEFT,
                                                TrackpadSender.STATE_CLICK
                                            )
                                            onGestureLabel("Left Click")
                                            lastSingleTapUpTime = now
                                        }
                                    }
                                    2 -> {
                                        haptics.click()
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_RIGHT,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        onGestureLabel("2F Tap → Right Click")
                                    }
                                    3 -> if (threeFingerMode != ThreeFingerMode.OFF) {
                                        haptics.click()
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_MIDDLE,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        onGestureLabel("3F Tap → Middle Click")
                                    }
                                }
                            } else if (totalDistance >= 26f) {
                                haptics.dragRelease()
                            }
                            maxPointers = 0
                            totalDistance = 0f
                            dragHapticAccum = 0f
                            prevTwoFingerSpan = 0f
                            prevFourFingerSpread = 0f
                        }
                    }
                }
            }
    ) {
        // Static dot grid drawn ONCE (never reads activePoints -> zero 120Hz redraw overhead!)
        StaticTrackpadDotGrid(modifier = Modifier.fillMaxSize())

        // Lightweight touch-ring overlay (reads state only in draw phase — zero recomposition!)
        TrackpadTouchOverlay(
            activePointsProvider = { activePointsState.value },
            holdCenterProvider = { holdCenterState.value },
            holdProgressProvider = { holdProgressState.floatValue },
            ringColor = accentColor,
            modifier = Modifier.fillMaxSize()
        )

        if (!hasActiveTouch) {
            Surface(
                color = Color(0x55081018),
                shape = CircleShape,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 12.dp)
            ) {
                Text(
                    text = if (enableHoldForDeck) {
                        "Hold pad for Deck · 2F Scroll/Pinch · Top Bar / 4F = Spaces"
                    } else {
                        "1F Move/Drag · 2F Scroll/Pinch · Top Bar / 4F = Spaces"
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
private fun StaticTrackpadDotGrid(modifier: Modifier = Modifier) {
    Canvas(modifier = modifier) {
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
    }
}

@Composable
private fun TrackpadTouchOverlay(
    activePointsProvider: () -> List<Offset>,
    holdCenterProvider: () -> Offset?,
    holdProgressProvider: () -> Float,
    ringColor: Color,
    modifier: Modifier = Modifier
) {
    Canvas(modifier = modifier) {
        val points = activePointsProvider()
        for (pt in points) {
            drawCircle(color = ringColor.copy(alpha = 0.24f), radius = 44f, center = pt)
            drawCircle(
                color = ringColor,
                radius = 28f,
                center = pt,
                style = Stroke(width = 3f)
            )
        }

        val ringCenter = holdCenterProvider()
        val progress = holdProgressProvider()
        if (ringCenter != null && progress > 0f) {
            val radius = 58f
            drawArc(
                color = Color(0xFFFBBF24),
                startAngle = -90f,
                sweepAngle = 360f * progress,
                useCenter = false,
                topLeft = Offset(ringCenter.x - radius, ringCenter.y - radius),
                size = Size(radius * 2f, radius * 2f),
                style = Stroke(width = 5f, cap = StrokeCap.Round)
            )
        }
    }
}

private fun pingHealthColor(isConnected: Boolean, rttMs: Long): Color = when {
    !isConnected -> Color(0xFF94A3B8)               // Disconnected: Slate
    rttMs in 0..25 -> Color(0xFF34D399)             // Excellent: Emerald
    rttMs in 26..75 || rttMs < 0 -> Color(0xFF38BDF8) // Good: Cyan
    rttMs in 76..180 -> Color(0xFFFBBF24)           // Fair: Amber
    else -> Color(0xFFFB7185)                       // Poor: Coral-Rose
}

private fun pingHealthSurfaceTop(isConnected: Boolean, rttMs: Long): Color = when {
    !isConnected -> Color(0x2864748B)
    rttMs in 0..25 -> Color(0x2C10B981)
    rttMs in 26..75 || rttMs < 0 -> Color(0x2A38BDF8)
    rttMs in 76..180 -> Color(0x2EF59E0B)
    else -> Color(0x30F43F5E)
}

private fun pingHealthSurfaceBottom(isConnected: Boolean, rttMs: Long): Color = when {
    !isConnected -> Color(0x3012101F)
    rttMs in 0..25 -> Color(0x2C061E1B)
    rttMs in 26..75 || rttMs < 0 -> Color(0x2C071A29)
    rttMs in 76..180 -> Color(0x2C1E150A)
    else -> Color(0x2E240B14)
}

private fun pingStatusLabel(isConnected: Boolean, rttMs: Long): String = when {
    !isConnected -> "Offline"
    rttMs >= 0 -> "${rttMs} ms"
    else -> "ADB Tunnel"
}

private data class BatteryTelemetry(
    val percent: Int = 100,
    val isCharging: Boolean = false,
    val isFull: Boolean = false,
    val healthLabel: String = "Good",
    val isHealthWarning: Boolean = false,
    val tempC: Float = 0f
) {
    val stateLabel: String
        get() = when {
            isFull && isCharging -> "Charged"
            isCharging -> "Charging"
            else -> "On Battery"
        }
}

@Composable
private fun rememberBatteryTelemetry(): BatteryTelemetry {
    val context = LocalContext.current
    var state by remember { mutableStateOf(parseBatteryIntent(context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)))) }

    DisposableEffect(context) {
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                state = parseBatteryIntent(intent)
            }
        }
        val filter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
        val sticky = context.registerReceiver(receiver, filter)
        if (sticky != null) {
            state = parseBatteryIntent(sticky)
        }
        onDispose {
            try {
                context.unregisterReceiver(receiver)
            } catch (_: Exception) {}
        }
    }
    return state
}

private fun parseBatteryIntent(intent: Intent?): BatteryTelemetry {
    if (intent == null) return BatteryTelemetry()
    val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
    val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
    val percent = if (level >= 0) ((level * 100f) / scale).roundToInt().coerceIn(0, 100) else 100

    val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, BatteryManager.BATTERY_STATUS_UNKNOWN)
    val plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0)
    val isFull = status == BatteryManager.BATTERY_STATUS_FULL
    val isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING || plugged != 0

    val tempTenths = intent.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0)
    val tempC = tempTenths / 10f

    val health = intent.getIntExtra(BatteryManager.EXTRA_HEALTH, BatteryManager.BATTERY_HEALTH_GOOD)
    val (healthLabel, isWarning) = when (health) {
        BatteryManager.BATTERY_HEALTH_OVERHEAT -> "Overheat" to true
        BatteryManager.BATTERY_HEALTH_DEAD -> "Degraded" to true
        BatteryManager.BATTERY_HEALTH_OVER_VOLTAGE -> "Overvolt" to true
        BatteryManager.BATTERY_HEALTH_UNSPECIFIED_FAILURE -> "Fault" to true
        BatteryManager.BATTERY_HEALTH_COLD -> "Cold" to true
        else -> if (tempC >= 41f) "Warm" to true else "Good" to false
    }

    return BatteryTelemetry(
        percent = percent,
        isCharging = isCharging,
        isFull = isFull,
        healthLabel = healthLabel,
        isHealthWarning = isWarning,
        tempC = tempC
    )
}

private fun batteryIconFor(b: BatteryTelemetry) = when {
    b.isCharging && !b.isFull -> Icons.Rounded.BatteryChargingFull
    b.isHealthWarning || b.percent <= 15 -> Icons.Rounded.BatteryAlert
    b.percent >= 90 -> Icons.Rounded.BatteryFull
    b.percent >= 65 -> Icons.Rounded.Battery6Bar
    b.percent >= 35 -> Icons.Rounded.Battery4Bar
    else -> Icons.Rounded.Battery2Bar
}

private fun batteryAccentFor(b: BatteryTelemetry): Color = when {
    b.isHealthWarning || b.percent <= 15 -> Color(0xFFFB7185) // Coral-Red warning
    b.percent <= 25 && !b.isCharging -> Color(0xFFFBBF24)     // Amber low
    b.isCharging -> Color(0xFF34D399)                         // Emerald charging
    else -> Color(0xFFE2E8F0)                                 // Clean crisp on-battery
}

@Composable
private fun CutoutBatteryStrip(
    battery: BatteryTelemetry,
    stripWidth: androidx.compose.ui.unit.Dp
) {
    val accent = batteryAccentFor(battery)
    val shortPower = when {
        battery.isFull && battery.isCharging -> "FULL"
        battery.isCharging -> "CHG"
        else -> "BAT"
    }

    // Occupies the landscape camera-cutout edge cleanly:
    // Top block sits above the center punch-hole; bottom block sits below it!
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.SpaceBetween,
        modifier = Modifier
            .width(stripWidth)
            .fillMaxHeight()
            .padding(vertical = 8.dp, horizontal = 2.dp)
    ) {
        // Top half (above punch-hole): Battery icon + percentage + CHG/BAT badge
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(3.dp),
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(12.dp))
                .background(Color(0x55080E18))
                .border(1.dp, accent.copy(alpha = 0.34f), RoundedCornerShape(12.dp))
                .padding(vertical = 8.dp, horizontal = 2.dp)
        ) {
            Icon(
                imageVector = batteryIconFor(battery),
                contentDescription = battery.stateLabel,
                tint = accent,
                modifier = Modifier.size(16.dp)
            )
            Text(
                text = "${battery.percent}%",
                color = Color.White,
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                maxLines = 1
            )
            Text(
                text = shortPower,
                color = accent,
                fontSize = 8.sp,
                fontWeight = FontWeight.ExtraBold,
                letterSpacing = 0.4.sp,
                maxLines = 1
            )
        }

        // Open center gap intentionally left clear for the camera punch-hole

        // Bottom half (below punch-hole): Battery health + temperature
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(2.dp),
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(12.dp))
                .background(Color(0x55080E18))
                .border(
                    1.dp,
                    if (battery.isHealthWarning) Color(0x66FB7185) else Color.White.copy(alpha = 0.14f),
                    RoundedCornerShape(12.dp)
                )
                .padding(vertical = 8.dp, horizontal = 2.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(6.dp)
                    .clip(CircleShape)
                    .background(if (battery.isHealthWarning) Color(0xFFFB7185) else Color(0xFF34D399))
            )
            Text(
                text = battery.healthLabel,
                color = if (battery.isHealthWarning) Color(0xFFFB7185) else Color.White.copy(alpha = 0.88f),
                fontSize = 8.5.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1
            )
            if (battery.tempC > 0f) {
                Text(
                    text = "${battery.tempC.roundToInt()}°C",
                    color = Color.White.copy(alpha = 0.58f),
                    fontSize = 8.5.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1
                )
            }
        }
    }
}

@Composable
private fun BatteryHealthPill(
    battery: BatteryTelemetry,
    modifier: Modifier = Modifier
) {
    val accent = batteryAccentFor(battery)
    val tempSuffix = if (battery.tempC > 0f) " · ${battery.tempC.roundToInt()}°C" else ""

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        modifier = modifier
            .clip(CircleShape)
            .background(Color(0x66080E18))
            .border(1.dp, accent.copy(alpha = 0.36f), CircleShape)
            .padding(horizontal = 10.dp, vertical = 6.dp)
    ) {
        Icon(
            imageVector = batteryIconFor(battery),
            contentDescription = battery.stateLabel,
            tint = accent,
            modifier = Modifier.size(15.dp)
        )
        Text(
            text = "${battery.percent}% · ${battery.stateLabel} · ${battery.healthLabel}$tempSuffix",
            color = Color.White.copy(alpha = 0.90f),
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            maxLines = 1
        )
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
