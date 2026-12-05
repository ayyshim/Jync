package dev.jync.companion.trackpad

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapShader
import android.graphics.Shader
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
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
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
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.SpaceDashboard
import androidx.compose.material.icons.rounded.Swipe
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Vibration
import androidx.compose.material.icons.rounded.ViewCarousel
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.ShaderBrush
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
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
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt
import kotlin.math.sqrt

private enum class ThreeFingerMode(val label: String) {
    OFF("3F Off"),        // Safe default: avoids Android's OS 3-finger screenshot gesture
    DRAG("3F Drag"),      // Opt-in if 3-finger screenshot is disabled in Android Settings
    SPACES("3F Spaces")
}

private enum class LandscapeSplitMode(
    val shortTop: String,
    val shortBottom: String,
    val pillLabel: String,
    val statusLabel: String
) {
    SPLIT_70_30("70", "30", "70-30", "Layout 70 / 30"),
    TRACKPAD_100("100", "0", "100-0", "Trackpad 100%"),
    DECK_100("0", "100", "0-100", "Deck 100%");

    fun next(): LandscapeSplitMode = when (this) {
        SPLIT_70_30 -> TRACKPAD_100
        TRACKPAD_100 -> DECK_100
        DECK_100 -> SPLIT_70_30
    }
}

/**
 * Apple Magic Trackpad wireless surface with tactile haptics, Android-screenshot-safe
 * Spaces/Mission Control Gesture Bar + 4-finger gestures, and integrated Mac Deck:
 * - Portrait mode: stationary single-finger press-and-hold (~480ms) reveals the 3-column Deck overlay.
 * - Landscape mode: 70% Trackpad (left) + 30% scrollable 3-per-row Deck grid (right).
 */
@Composable
fun MacTrackpadScreen(
    startInDeckOnly: Boolean = false,
    isMonitorActive: Boolean = false,
    onOpenMonitor: (() -> Unit)? = null,
    onReturnToMonitor: (() -> Unit)? = null,
    modifier: Modifier = Modifier
) {
    val configuration = LocalConfiguration.current
    val isLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
    val context = LocalContext.current
    val haptics = remember(context) { TrackpadHaptics(context) }

    val isConnected by MuxServer.isConnected.collectAsState()
    val peerOs by MuxServer.peerOs.collectAsState()
    val isLinuxHost = peerOs.isLinuxLike
    val lanRttMs by LanDirectClient.lanRttMs.collectAsState()
    val deckApps by DeckStore.apps.collectAsState()
    val hapticsEnabled by TrackpadHaptics.isEnabled.collectAsState()
    val clockTime12h = rememberClockTime12h()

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
    var showPortraitDeckOverlay by remember { mutableStateOf(startInDeckOnly) }
    var splitModeName by rememberSaveable {
        mutableStateOf(
            if (startInDeckOnly) LandscapeSplitMode.DECK_100.name else LandscapeSplitMode.SPLIT_70_30.name
        )
    }
    LaunchedEffect(startInDeckOnly) {
        if (startInDeckOnly) {
            splitModeName = LandscapeSplitMode.DECK_100.name
            showPortraitDeckOverlay = true
        }
    }
    val splitMode = remember(splitModeName) {
        LandscapeSplitMode.entries.firstOrNull { it.name == splitModeName } ?: LandscapeSplitMode.SPLIT_70_30
    }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }
    var windowPickerBundleId by remember { mutableStateOf<String?>(null) }

    fun setGestureLabelIfChanged(label: String) {
        if (lastGestureLabel != label) lastGestureLabel = label
    }

    fun toggleHaptics() {
        val nowEnabled = TrackpadHaptics.toggle(context)
        if (nowEnabled) {
            haptics.click()
        }
        setGestureLabelIfChanged(if (nowEnabled) "Haptics On" else "Haptics Off")
    }

    fun cycleLandscapeLayout() {
        val next = splitMode.next()
        splitModeName = next.name
        haptics.gestureConfirm()
        setGestureLabelIfChanged(next.statusLabel)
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

    Box(modifier = modifier.fillMaxSize()) {
    if (isLandscape) {
        val battery = rememberBatteryTelemetry()
        val density = LocalDensity.current
        val layoutDirection = LocalLayoutDirection.current
        val cutoutInsets = WindowInsets.displayCutout
        val leftCutoutDp = with(density) { cutoutInsets.getLeft(density, layoutDirection).toDp() }
        val rightCutoutDp = with(density) { cutoutInsets.getRight(density, layoutDirection).toDp() }
        val hasLeftCutout = leftCutoutDp >= 12.dp
        val hasRightCutout = !hasLeftCutout && rightCutoutDp >= 12.dp

        val showTrackpad = splitMode != LandscapeSplitMode.DECK_100
        val showDeck = splitMode != LandscapeSplitMode.TRACKPAD_100
        val isFullDeck = splitMode == LandscapeSplitMode.DECK_100
        val padWeight = if (splitMode == LandscapeSplitMode.SPLIT_70_30) 0.70f else 1f
        val deckWeight = if (splitMode == LandscapeSplitMode.SPLIT_70_30) 0.30f else 1f

        Row(
            modifier = Modifier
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
                CutoutSafeAreaStrip(
                    clockTime = clockTime12h,
                    battery = battery,
                    splitMode = splitMode,
                    hapticsEnabled = hapticsEnabled,
                    isMonitorActive = isMonitorActive,
                    accentColor = pingAccent,
                    onOpenMonitor = onOpenMonitor?.let { cb ->
                        {
                            haptics.click()
                            cb()
                        }
                    },
                    onCycleLayout = ::cycleLandscapeLayout,
                    onToggleHaptics = ::toggleHaptics,
                    stripWidth = leftCutoutDp.coerceAtLeast(40.dp)
                )
            }

            if (showTrackpad) {
                // 70% or 100% Frosted Trackpad side (no title, bigger Spaces strip, ping-health animated surface)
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

                        // Fallback clock + battery + layout + haptic pills when device has no landscape display cutout
                        if (!hasLeftCutout && !hasRightCutout) {
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                modifier = Modifier
                                    .align(Alignment.BottomStart)
                                    .padding(10.dp)
                            ) {
                                BatteryHealthPill(
                                    clockTime = clockTime12h,
                                    battery = battery
                                )
                                if (onOpenMonitor != null) {
                                    GlassActionPill(
                                        label = "Monitor",
                                        selected = isMonitorActive,
                                        icon = Icons.Rounded.DesktopWindows,
                                        onClick = {
                                            haptics.click()
                                            onOpenMonitor()
                                        }
                                    )
                                }
                                GlassActionPill(
                                    label = splitMode.pillLabel,
                                    selected = splitMode != LandscapeSplitMode.SPLIT_70_30,
                                    icon = Icons.Rounded.SpaceDashboard,
                                    onClick = ::cycleLandscapeLayout
                                )
                                GlassActionPill(
                                    label = if (hapticsEnabled) "Haptic" else "Muted",
                                    selected = hapticsEnabled,
                                    icon = Icons.Rounded.Vibration,
                                    onClick = ::toggleHaptics
                                )
                            }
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

            if (showDeck) {
                // 30% (3 columns) or 100% (6 columns) Scrollable Smart Deck Rail
                Column(
                    modifier = Modifier
                        .weight(deckWeight)
                        .fillMaxHeight()
                        .clip(RoundedCornerShape(20.dp))
                        .background(Color.White.copy(alpha = 0.06f))
                        .border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(20.dp))
                        .padding(horizontal = if (isFullDeck) 14.dp else 8.dp, vertical = 8.dp),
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
                            Text(
                                text = if (isFullDeck) "Deck · 100%" else "Deck",
                                color = Color.White,
                                fontSize = if (isFullDeck) 16.sp else 13.sp,
                                fontWeight = FontWeight.Bold
                            )
                            if (!hasLeftCutout && !hasRightCutout && isFullDeck) {
                                GlassActionPill(
                                    label = splitMode.pillLabel,
                                    selected = true,
                                    icon = Icons.Rounded.SpaceDashboard,
                                    onClick = ::cycleLandscapeLayout
                                )
                            }
                        }

                        DeckStateLegend(compact = !isFullDeck)
                    }

                    if (deckApps.isEmpty()) {
                        DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
                    } else {
                        DeckIconGrid(
                            apps = deckApps,
                            compact = !isFullDeck,
                            columns = if (isFullDeck) 6 else 3,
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

            if (hasRightCutout) {
                CutoutSafeAreaStrip(
                    clockTime = clockTime12h,
                    battery = battery,
                    splitMode = splitMode,
                    hapticsEnabled = hapticsEnabled,
                    isMonitorActive = isMonitorActive,
                    accentColor = pingAccent,
                    onOpenMonitor = onOpenMonitor?.let { cb ->
                        {
                            haptics.click()
                            cb()
                        }
                    },
                    onCycleLayout = ::cycleLandscapeLayout,
                    onToggleHaptics = ::toggleHaptics,
                    stripWidth = rightCutoutDp.coerceAtLeast(40.dp)
                )
            }
        }
    } else {
        // Portrait Mode: Large Multi-Touch Trackpad with Press-and-Hold Deck Overlay
        Column(
            modifier = Modifier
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
                        text = "Trackpad",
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
                        label = if (hapticsEnabled) "Hap" else "Off",
                        selected = hapticsEnabled,
                        icon = Icons.Rounded.Vibration,
                        onClick = ::toggleHaptics
                    )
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
                                    text = "Deck",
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
                    lastGestureLabel = if (isLinuxHost) "Back (Alt+←)" else "Back (⌘[)"
                }
                TrackpadIconButton(icon = Icons.AutoMirrored.Rounded.ArrowForward, contentDescription = "Forward") {
                    haptics.click()
                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_NAV_FORWARD)
                    lastGestureLabel = if (isLinuxHost) "Forward (Alt+→)" else "Forward (⌘])"
                }
            }

            // OS-Aware Quick Shortcuts Strip (macOS vs Omarchy/Linux)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(7.dp)
            ) {
                if (isLinuxHost) {
                    GlassActionPill("Expo", icon = Icons.Rounded.ViewCarousel) {
                        haptics.gestureConfirm()
                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                        lastGestureLabel = "Expo Overview"
                    }
                    GlassActionPill("Walker", icon = Icons.Rounded.Apps) {
                        haptics.gestureConfirm()
                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_LAUNCHPAD)
                        lastGestureLabel = "Walker Launcher"
                    }
                    GlassActionPill("Alt Tab") {
                        haptics.click()
                        TrackpadSender.sendKeyPress(TrackpadSender.KVK_TAB, TrackpadSender.MOD_OPTION)
                        lastGestureLabel = "Alt+Tab"
                    }
                    GlassActionPill("Ctrl C") {
                        haptics.click()
                        TrackpadSender.sendKeyPress(TrackpadSender.KVK_C, TrackpadSender.MOD_CTRL)
                    }
                    GlassActionPill("Ctrl V") {
                        haptics.click()
                        TrackpadSender.sendKeyPress(TrackpadSender.KVK_V, TrackpadSender.MOD_CTRL)
                    }
                    GlassActionPill("Ctrl Z") {
                        haptics.click()
                        TrackpadSender.sendKeyPress(TrackpadSender.KVK_Z, TrackpadSender.MOD_CTRL)
                    }
                    GlassActionPill("Ctrl W") {
                        haptics.click()
                        TrackpadSender.sendKeyPress(TrackpadSender.KVK_W, TrackpadSender.MOD_CTRL)
                    }
                } else {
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
                            text = "Type text to send to desktop…",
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

    // Floating Back-to-Monitor pill when opened from the active Monitor view
    if (onReturnToMonitor != null) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            modifier = Modifier
                .align(Alignment.BottomStart)
                .padding(start = 14.dp, bottom = 14.dp)
                .clip(CircleShape)
                .background(Color(0xE0071220))
                .border(1.dp, Color(0xFF38BDF8), CircleShape)
                .clickable {
                    haptics.click()
                    onReturnToMonitor()
                }
                .padding(horizontal = 14.dp, vertical = 8.dp)
        ) {
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                contentDescription = "Back to Monitor",
                tint = Color(0xFF38BDF8),
                modifier = Modifier.size(15.dp)
            )
            Text(
                text = "Back to Monitor",
                color = Color.White,
                fontSize = 11.5.sp,
                fontWeight = FontWeight.Bold
            )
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
    val peerOs by MuxServer.peerOs.collectAsState()
    val isLinux = peerOs.isLinuxLike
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
            .pointerInput(isLinux) {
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
                                        onGestureLabel(if (isLinux) "Next Workspace →" else "Next Space →")
                                    } else {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                        onGestureLabel(if (isLinux) "← Prev Workspace" else "← Previous Space")
                                    }
                                } else if (abs(dy) > vThreshold && abs(dy) > abs(dx)) {
                                    triggered = true
                                    haptics.gestureConfirm()
                                    if (dy < 0) {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                        onGestureLabel(if (isLinux) "Expo Overview" else "Mission Control")
                                    } else {
                                        TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                        onGestureLabel(if (isLinux) "Cycle Windows" else "App Exposé")
                                    }
                                }
                            }
                            active.forEach { it.consume() }
                        } else if (tracking) {
                            if (!triggered) {
                                haptics.gestureConfirm()
                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_MISSION_CONTROL)
                                onGestureLabel(if (isLinux) "Expo Overview" else "Mission Control")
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
                    text = if (isLinux) {
                        "◀ ▶ Workspaces   ·   ▲ / Tap Expo   ·   ▼ Cycle Win"
                    } else {
                        "◀ ▶ Spaces   ·   ▲ / Tap Mission Control   ·   ▼ Exposé"
                    },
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

private class FrostTrailNode(
    val x: Float,
    val y: Float,
    val prevX: Float,
    val prevY: Float,
    val hasPrev: Boolean,
    val timeNs: Long,
    val radiusPx: Float
)

private const val FROST_REFROST_DURATION_NS = 1_650_000_000L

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
    val density = LocalDensity.current
    val baseFingerRadiusPx = with(density) { 26.dp.toPx() }
    val minTrailSpacingPx = with(density) { 5.dp.toPx() }
    val tapSlopPx = with(density) { 12.dp.toPx() }
    val tapDragPromotePx = with(density) { 5.dp.toPx() }
    val twoFingerTapSlopPx = with(density) { 10.dp.toPx() }
    val twoFingerScrollLockPx = with(density) { 8.dp.toPx() }
    val twoFingerPinchLockPx = with(density) { 22.dp.toPx() }
    val twoFingerPinchStepPx = with(density) { 34.dp.toPx() }
    val twoFingerMinSpanPx = with(density) { 22.dp.toPx() }
    val twoFingerMaxSpanPx = with(density) { 155.dp.toPx() }
    val twoFingerMaxSpanChangePx = with(density) { 12.dp.toPx() }
    val edgePalmMarginPx = with(density) { 14.dp.toPx() }

    val activePointsState = remember { mutableStateOf<List<Offset>>(emptyList()) }
    val holdProgressState = remember { mutableFloatStateOf(0f) }
    val holdCenterState = remember { mutableStateOf<Offset?>(null) }
    var hasActiveTouch by remember { mutableStateOf(false) }

    // Zero-recomposition frosted-glass wipe trail state (read ONLY inside Canvas draw pass!)
    val frostTrail = remember { ArrayList<FrostTrailNode>(220) }
    val activePointerLastPos = remember { HashMap<Long, Offset>(8) }
    val frostClockNanos = remember { mutableLongStateOf(0L) }
    var frostAnimActive by remember { mutableStateOf(false) }

    // Auto-sleeping Choreographer clock: ticks smoothly while frost is melting/re-frosting,
    // and sleeps completely (0% CPU/GPU) as soon as the glass has fully frosted back over!
    LaunchedEffect(frostAnimActive) {
        if (!frostAnimActive) return@LaunchedEffect
        while (true) {
            withFrameNanos { /* sync to display vsync */ }
            val nowNs = System.nanoTime()
            frostClockNanos.longValue = nowNs
            val cutoff = nowNs - FROST_REFROST_DURATION_NS
            while (frostTrail.isNotEmpty() && frostTrail[0].timeNs < cutoff) {
                frostTrail.removeAt(0)
            }
            if (frostTrail.isEmpty() && activePointsState.value.isEmpty()) {
                frostAnimActive = false
                break
            }
        }
    }

    val surfaceShape = RoundedCornerShape(24.dp)

    Box(
        modifier = modifier
            .clip(surfaceShape)
            // Deep, vibrant clear-glass base revealed wherever your finger wipes away the frost!
            .background(
                Brush.verticalGradient(
                    listOf(
                        Color(0xFF0A1424),
                        Color(0xFF070F1C)
                    )
                )
            )
            .background(
                Brush.linearGradient(
                    colors = listOf(
                        surfaceTop.copy(alpha = 0.92f),
                        accentColor.copy(alpha = 0.24f),
                        surfaceBottom.copy(alpha = 0.95f)
                    )
                )
            )
            .systemGestureExclusion()
            .pointerInput(threeFingerMode, enableHoldForDeck) {
                awaitPointerEventScope {
                    var maxPointers = 0
                    var totalDistance = 0f
                    var dragHapticAccum = 0f
                    var gestureStartTime = 0L
                    var lastSingleTapUpTime = 0L
                    var tapStreak = 0
                    var pendingTapDrag = false
                    var isTapDragging = false
                    var isThreeFingerDragging = false
                    var multiSwipeTriggered = false
                    var holdTriggered = false
                    var holdJob: Job? = null

                    var accumDx = 0f
                    var accumDy = 0f
                    var prevTwoFingerSpan = 0f
                    var accumPinch = 0f
                    var twoFingerScrollAccum = 0f
                    var twoFingerLock = 0 // 0 = undecided, 1 = scroll (pinch cancelled), 2 = pinch (scroll cancelled)
                    var prevFourFingerSpread = 0f
                    var fourFingerAccumDx = 0f
                    var fourFingerAccumDy = 0f

                    // Precision 2-finger right-click guards (prevents thumb-split, palm/edge brush, & scroll-lift right clicks!)
                    var secondFingerDownTime = 0L
                    var twoFingerSimultaneousStart = 0L
                    var twoFingerSimultaneousMs = 0L
                    var initialTwoFingerSpan = 0f
                    var maxTwoFingerSpanChange = 0f
                    var twoFingerEdgeRejected = false
                    var didTwoFingerScrollOrPinch = false

                    fun isNearOuterEdge(pos: Offset): Boolean {
                        val w = size.width.toFloat()
                        val h = size.height.toFloat()
                        return pos.x < edgePalmMarginPx || pos.x > (w - edgePalmMarginPx) ||
                            pos.y < edgePalmMarginPx || pos.y > (h - edgePalmMarginPx)
                    }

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

                        // Record finger-wiped frost marks per pointerId (supports multi-finger parallel ribbons!)
                        val nowNs = System.nanoTime()
                        if (touching) {
                            var anyAdded = false
                            val activeIds = HashSet<Long>(active.size * 2)
                            for (c in active) {
                                val pid = c.id.value
                                activeIds.add(pid)
                                val pos = c.position
                                val prev = activePointerLastPos[pid]
                                if (prev == null || hypot(pos.x - prev.x, pos.y - prev.y) >= minTrailSpacingPx) {
                                    val radius = if (active.size >= 2) baseFingerRadiusPx * 0.90f else baseFingerRadiusPx
                                    frostTrail.add(
                                        FrostTrailNode(
                                            x = pos.x,
                                            y = pos.y,
                                            prevX = prev?.x ?: pos.x,
                                            prevY = prev?.y ?: pos.y,
                                            hasPrev = prev != null,
                                            timeNs = nowNs,
                                            radiusPx = radius
                                        )
                                    )
                                    if (frostTrail.size > 200) {
                                        frostTrail.removeAt(0)
                                    }
                                    activePointerLastPos[pid] = pos
                                    anyAdded = true
                                }
                            }
                            activePointerLastPos.keys.retainAll(activeIds)
                            if (anyAdded || !frostAnimActive) {
                                frostClockNanos.longValue = nowNs
                                if (!frostAnimActive) frostAnimActive = true
                            }
                        } else if (activePointerLastPos.isNotEmpty()) {
                            activePointerLastPos.clear()
                        }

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
                                twoFingerScrollAccum = 0f
                                twoFingerLock = 0
                                prevFourFingerSpread = 0f
                                fourFingerAccumDx = 0f
                                fourFingerAccumDy = 0f
                                multiSwipeTriggered = false
                                holdTriggered = false
                                secondFingerDownTime = 0L
                                twoFingerSimultaneousStart = 0L
                                twoFingerSimultaneousMs = 0L
                                initialTwoFingerSpan = 0f
                                maxTwoFingerSpanChange = 0f
                                twoFingerEdgeRejected = false
                                didTwoFingerScrollOrPinch = false

                                if (active.size == 1 && (now - lastSingleTapUpTime) in 35L..280L) {
                                    // Defer Tap-and-Drag until finger actually slides (>= 5dp) so
                                    // quick Double-Tap / Triple-Tap cleanly selects words & lines!
                                    pendingTapDrag = true
                                    haptics.touchDown()
                                } else {
                                    pendingTapDrag = false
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

                            if (active.size == 2) {
                                if (secondFingerDownTime == 0L) {
                                    secondFingerDownTime = now
                                }
                                if (twoFingerSimultaneousStart == 0L) {
                                    twoFingerSimultaneousStart = now
                                }
                                val heldMs = now - twoFingerSimultaneousStart
                                if (heldMs > twoFingerSimultaneousMs) {
                                    twoFingerSimultaneousMs = heldMs
                                }
                                val spanNow = hypot(
                                    active[0].position.x - active[1].position.x,
                                    active[0].position.y - active[1].position.y
                                )
                                if (initialTwoFingerSpan == 0f) {
                                    initialTwoFingerSpan = spanNow
                                    if (isNearOuterEdge(active[0].position) || isNearOuterEdge(active[1].position)) {
                                        twoFingerEdgeRejected = true
                                    }
                                } else {
                                    val spanDelta = abs(spanNow - initialTwoFingerSpan)
                                    if (spanDelta > maxTwoFingerSpanChange) {
                                        maxTwoFingerSpanChange = spanDelta
                                    }
                                }
                            } else if (twoFingerSimultaneousStart != 0L) {
                                val heldMs = now - twoFingerSimultaneousStart
                                if (heldMs > twoFingerSimultaneousMs) {
                                    twoFingerSimultaneousMs = heldMs
                                }
                                twoFingerSimultaneousStart = 0L
                            }

                            if (active.size > maxPointers) {
                                maxPointers = active.size
                                if (maxPointers > 1) {
                                    cancelHold()
                                    pendingTapDrag = false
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
                                    if (pendingTapDrag && totalDistance >= tapDragPromotePx) {
                                        pendingTapDrag = false
                                        isTapDragging = true
                                        haptics.dragStart()
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_LEFT,
                                            TrackpadSender.STATE_DOWN
                                        )
                                        onGestureLabel("1F Dragging")
                                    }
                                    if (abs(dx) > 0.15f || abs(dy) > 0.15f) {
                                        // Suppress tiny 1-2px finger wobble while waiting to see if Tap #2 is a Double-Click!
                                        if (!pendingTapDrag) {
                                            TrackpadSender.sendMouseMoveFloat(dx, dy)
                                            val tickThreshold = if (isTapDragging) 38f else 64f
                                            if (dragHapticAccum >= tickThreshold) {
                                                dragHapticAccum = 0f
                                                haptics.dragTick(heavy = isTapDragging)
                                            }
                                            if (!isTapDragging) onGestureLabel("1F Pointer")
                                        }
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

                                        if (twoFingerLock == 0) {
                                            twoFingerScrollAccum += stepDist
                                            accumPinch += deltaSpan

                                            if (twoFingerScrollAccum >= twoFingerScrollLockPx &&
                                                twoFingerScrollAccum > abs(accumPinch) * 1.15f
                                            ) {
                                                // Lock into Scroll for the entire gesture -> cancel any pinch!
                                                twoFingerLock = 1
                                                accumPinch = 0f
                                            } else if (abs(accumPinch) >= twoFingerPinchLockPx &&
                                                abs(accumPinch) > twoFingerScrollAccum * 1.35f
                                            ) {
                                                // Lock into Pinch Zoom -> suppress accidental scroll jitter
                                                twoFingerLock = 2
                                            }
                                        }

                                        when (twoFingerLock) {
                                            1 -> {
                                                // Scroll locked: ignore all span drift / accidental pinch mid-scroll!
                                                accumPinch = 0f
                                                if (abs(dx) > 0.2f || abs(dy) > 0.2f) {
                                                    didTwoFingerScrollOrPinch = true
                                                    TrackpadSender.sendScrollFloat(dx * 2.2f, dy * 2.2f)
                                                    if (dragHapticAccum >= 48f) {
                                                        dragHapticAccum = 0f
                                                        haptics.dragTick(heavy = false)
                                                    }
                                                    onGestureLabel("2F Scroll")
                                                }
                                            }
                                            2 -> {
                                                accumPinch += deltaSpan
                                                if (accumPinch >= twoFingerPinchStepPx) {
                                                    didTwoFingerScrollOrPinch = true
                                                    haptics.gestureConfirm()
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_IN)
                                                    onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "2F Pinch Zoom In (Ctrl+)" else "2F Pinch Zoom In (⌘+)")
                                                    accumPinch = 0f
                                                } else if (accumPinch <= -twoFingerPinchStepPx) {
                                                    didTwoFingerScrollOrPinch = true
                                                    haptics.gestureConfirm()
                                                    TrackpadSender.sendGesture(TrackpadSender.GESTURE_ZOOM_OUT)
                                                    onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "2F Pinch Zoom Out (Ctrl-)" else "2F Pinch Zoom Out (⌘-)")
                                                    accumPinch = 0f
                                                }
                                            }
                                            else -> {
                                                // Undecided first few dp: emit smooth scroll immediately if fingers move parallel
                                                if (abs(deltaSpan) < 6f && (abs(dx) > 0.3f || abs(dy) > 0.3f)) {
                                                    didTwoFingerScrollOrPinch = true
                                                    TrackpadSender.sendScrollFloat(dx * 2.2f, dy * 2.2f)
                                                    onGestureLabel("2F Scroll")
                                                }
                                            }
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
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "3F Up → Expo Overview" else "3F Up → Mission Control")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "3F Down → Cycle Windows" else "3F Down → App Exposé")
                                            }
                                        } else if (abs(accumDx) > threshold && abs(accumDx) > abs(accumDy)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
                                            if (accumDx < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "3F Left → Next Workspace" else "3F Left → Next Space")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "3F Right → Prev Workspace" else "3F Right → Previous Space")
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
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "4F Pinch → Walker" else "4F Pinch → Spotlight")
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
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "4F Up → Expo Overview" else "4F Up → Mission Control")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_APP_EXPOSE)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "4F Down → Cycle Windows" else "4F Down → App Exposé")
                                            }
                                        } else if (!multiSwipeTriggered && abs(fourFingerAccumDx) > swipeThreshold && abs(fourFingerAccumDx) > abs(fourFingerAccumDy)) {
                                            multiSwipeTriggered = true
                                            haptics.gestureConfirm()
                                            if (fourFingerAccumDx < 0) {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_RIGHT)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "4F Left → Next Workspace" else "4F Left → Next Space")
                                            } else {
                                                TrackpadSender.sendGesture(TrackpadSender.GESTURE_SPACE_LEFT)
                                                onGestureLabel(if (MuxServer.peerOs.value.isLinuxLike) "4F Right → Prev Workspace" else "4F Right → Previous Space")
                                            }
                                        }
                                    }
                                    active.forEach { it.consume() }
                                }
                            }
                        } else if (maxPointers > 0) {
                            cancelHold()
                            pendingTapDrag = false
                            val elapsed = System.currentTimeMillis() - gestureStartTime
                            if (holdTriggered) {
                                holdTriggered = false
                            } else if (isTapDragging) {
                                TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_UP)
                                haptics.dragRelease()
                                isTapDragging = false
                                lastSingleTapUpTime = 0L
                                tapStreak = 0
                            } else if (isThreeFingerDragging) {
                                TrackpadSender.sendMouseButton(TrackpadSender.BUTTON_LEFT, TrackpadSender.STATE_UP)
                                haptics.dragRelease()
                                isThreeFingerDragging = false
                            } else if (elapsed < 270L && totalDistance < tapSlopPx) {
                                val nowUp = System.currentTimeMillis()
                                if (twoFingerSimultaneousStart != 0L) {
                                    val heldMs = nowUp - twoFingerSimultaneousStart
                                    if (heldMs > twoFingerSimultaneousMs) twoFingerSimultaneousMs = heldMs
                                    twoFingerSimultaneousStart = 0L
                                }

                                fun fireSingleTapLeftOrMulti() {
                                    // Always emit STATE_CLICK so macOS RemoteInputInjector increments native
                                    // CGEvent clickState (1 -> 2 -> 3) for crisp Double-Click word select & Triple-Click line select!
                                    tapStreak = if (nowUp - lastSingleTapUpTime in 30L..380L) {
                                        (tapStreak % 3) + 1
                                    } else {
                                        1
                                    }
                                    lastSingleTapUpTime = nowUp
                                    if (tapStreak >= 2) {
                                        haptics.gestureConfirm()
                                    } else {
                                        haptics.click()
                                    }
                                    TrackpadSender.sendMouseButton(
                                        TrackpadSender.BUTTON_LEFT,
                                        TrackpadSender.STATE_CLICK
                                    )
                                    onGestureLabel(
                                        when (tapStreak) {
                                            2 -> "Double Click"
                                            3 -> "Triple Click"
                                            else -> "Left Click"
                                        }
                                    )
                                }

                                when (maxPointers) {
                                    1 -> fireSingleTapLeftOrMulti()
                                    2 -> {
                                        val arrivalGapMs = if (secondFingerDownTime > 0L) {
                                            secondFingerDownTime - gestureStartTime
                                        } else {
                                            Long.MAX_VALUE
                                        }
                                        val isDeliberateTwoFingerTap = !didTwoFingerScrollOrPinch &&
                                            !twoFingerEdgeRejected &&
                                            totalDistance < twoFingerTapSlopPx &&
                                            arrivalGapMs <= 95L &&
                                            twoFingerSimultaneousMs >= 24L &&
                                            initialTwoFingerSpan in twoFingerMinSpanPx..twoFingerMaxSpanPx &&
                                            maxTwoFingerSpanChange < twoFingerMaxSpanChangePx

                                        if (isDeliberateTwoFingerTap) {
                                            tapStreak = 0
                                            haptics.click()
                                            TrackpadSender.sendMouseButton(
                                                TrackpadSender.BUTTON_RIGHT,
                                                TrackpadSender.STATE_CLICK
                                            )
                                            onGestureLabel("2F Tap → Right Click")
                                        } else if (!didTwoFingerScrollOrPinch && (
                                            twoFingerEdgeRejected ||
                                                initialTwoFingerSpan < twoFingerMinSpanPx ||
                                                initialTwoFingerSpan > twoFingerMaxSpanPx ||
                                                twoFingerSimultaneousMs < 24L
                                            )
                                        ) {
                                            // Accidental thumb-split, 1-frame ghost touch, or palm/edge brush -> treat as Left Click!
                                            fireSingleTapLeftOrMulti()
                                        }
                                    }
                                    3 -> if (threeFingerMode != ThreeFingerMode.OFF) {
                                        tapStreak = 0
                                        haptics.click()
                                        TrackpadSender.sendMouseButton(
                                            TrackpadSender.BUTTON_MIDDLE,
                                            TrackpadSender.STATE_CLICK
                                        )
                                        onGestureLabel("3F Tap → Middle Click")
                                    }
                                }
                            } else if (totalDistance >= tapSlopPx) {
                                haptics.dragRelease()
                                tapStreak = 0
                            }
                            maxPointers = 0
                            totalDistance = 0f
                            dragHapticAccum = 0f
                            prevTwoFingerSpan = 0f
                            accumPinch = 0f
                            twoFingerScrollAccum = 0f
                            twoFingerLock = 0
                            prevFourFingerSpread = 0f
                        }
                    }
                }
            }
    ) {
        // 1. Underlying clear glass luminous micro-grid + glossy reflection (revealed where frost is wiped!)
        ClearGlassUnderlay(
            accentColor = accentColor,
            modifier = Modifier.fillMaxSize()
        )

        // 2. Real frosted-glass coating with procedural ice grain + BlendMode.DstOut finger-wiped trail
        //    that organically melts clear under your swipe and re-frosts smoothly back over ~1.55s!
        FrostedGlassTrailLayer(
            frostTrail = frostTrail,
            activePointsProvider = { activePointsState.value },
            clockNanosProvider = { frostClockNanos.longValue },
            accentColor = accentColor,
            fingerRadiusPx = baseFingerRadiusPx,
            modifier = Modifier.fillMaxSize()
        )

        // 3. Subtle specular fingertip ring + hold-for-Deck progress + beveled frosted glass edge rim
        TrackpadTouchOverlay(
            activePointsProvider = { activePointsState.value },
            holdCenterProvider = { holdCenterState.value },
            holdProgressProvider = { holdProgressState.floatValue },
            ringColor = accentColor,
            modifier = Modifier
                .fillMaxSize()
                .border(
                    width = 1.25.dp,
                    brush = Brush.linearGradient(
                        listOf(
                            Color.White.copy(alpha = 0.44f),
                            accentColor.copy(alpha = 0.36f),
                            Color.White.copy(alpha = 0.16f)
                        )
                    ),
                    shape = surfaceShape
                )
        )

        if (!hasActiveTouch) {
            Surface(
                color = Color(0x66081018),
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
                    color = Color.White.copy(alpha = 0.78f),
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                )
            }
        }
    }
}

private fun createFrostNoiseShaderBrush(): ShaderBrush {
    val size = 192
    val pixels = IntArray(size * size)
    var seed = 0x5A17C93B
    for (i in pixels.indices) {
        // Fast deterministic xorshift32 crystalline frost micro-grain
        seed = seed xor (seed shl 13)
        seed = seed xor (seed ushr 17)
        seed = seed xor (seed shl 5)
        val v = (seed ushr 24) and 0xFF
        pixels[i] = when {
            v > 234 -> (0x3A shl 24) or 0xFFFFFF // crisp ice crystal sparkle
            v > 188 -> (0x22 shl 24) or 0xEEF6FF // bright frosted grain
            v > 115 -> (0x14 shl 24) or 0xD8E8FA // soft mist grain
            v < 34  -> (0x18 shl 24) or 0x94B4D8 // subtle etched depth pore
            else    -> (0x0A shl 24) or 0xE2EEFC
        }
    }
    val bmp = Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888)
    val shader = BitmapShader(bmp, Shader.TileMode.REPEAT, Shader.TileMode.REPEAT)
    return ShaderBrush(shader)
}

@Composable
private fun ClearGlassUnderlay(
    accentColor: Color,
    modifier: Modifier = Modifier
) {
    Canvas(modifier = modifier) {
        // Subtle glossy diagonal sheen revealed cleanly whenever the frost is wiped away
        drawRect(
            brush = Brush.linearGradient(
                colors = listOf(
                    accentColor.copy(alpha = 0.28f),
                    Color.Transparent,
                    accentColor.copy(alpha = 0.16f)
                ),
                start = Offset(0f, 0f),
                end = Offset(size.width, size.height)
            )
        )
        // Sharp luminous micro-dot grid underneath the frost
        val step = 26.dp.toPx()
        val dotColor = accentColor.copy(alpha = 0.42f)
        val dotHighlight = Color.White.copy(alpha = 0.24f)
        var x = step
        while (x < size.width) {
            var y = step
            while (y < size.height) {
                drawCircle(color = dotColor, radius = 2.0f, center = Offset(x, y))
                drawCircle(color = dotHighlight, radius = 0.9f, center = Offset(x, y))
                y += step
            }
            x += step
        }
    }
}

@Composable
private fun FrostedGlassTrailLayer(
    frostTrail: List<FrostTrailNode>,
    activePointsProvider: () -> List<Offset>,
    clockNanosProvider: () -> Long,
    accentColor: Color,
    fingerRadiusPx: Float,
    modifier: Modifier = Modifier
) {
    val frostGrainBrush = remember { createFrostNoiseShaderBrush() }

    Canvas(
        modifier = modifier.graphicsLayer {
            // Required so BlendMode.DstOut erases ONLY the frost sheet, exposing the clear glass underneath!
            compositingStrategy = CompositingStrategy.Offscreen
        }
    ) {
        val nowNs = clockNanosProvider()
        val activePts = activePointsProvider()

        // 1. Milky translucent frosted glass base coat (diffuses the glowing clear layer beneath)
        drawRect(
            brush = Brush.linearGradient(
                colors = listOf(
                    Color(0x7AEAF4FF),
                    Color(0x62D3E3F7),
                    Color(0x70BED5F0)
                ),
                start = Offset(0f, 0f),
                end = Offset(size.width, size.height)
            )
        )
        // Gentle ping-health tint infused into the frost sheet
        drawRect(
            brush = Brush.verticalGradient(
                colors = listOf(
                    accentColor.copy(alpha = 0.16f),
                    Color(0x220E182A),
                    accentColor.copy(alpha = 0.12f)
                )
            )
        )
        // Top-edge frosted specular reflection band
        drawRect(
            brush = Brush.verticalGradient(
                colors = listOf(
                    Color.White.copy(alpha = 0.28f),
                    Color.White.copy(alpha = 0.06f),
                    Color.Transparent
                ),
                startY = 0f,
                endY = size.height * 0.28f
            )
        )
        // Procedural etched frosted-glass crystalline micro-grain
        drawRect(brush = frostGrainBrush, alpha = 1f)

        // 2. Wipe crystal-clear marks through the frost sheet along each finger swipe!
        val n = frostTrail.size
        if (n > 0) {
            for (i in 0 until n) {
                val cur = frostTrail[i]
                val rawLife = (1f - (nowNs - cur.timeNs).toFloat() / FROST_REFROST_DURATION_NS).coerceIn(0f, 1f)
                if (rawLife <= 0.005f) continue

                // Smoothstep ease: stays crisp behind fingertip, then frost creeps back organically from edges inward
                val clear = rawLife * rawLife * (3f - 2f * rawLife)
                val widthScale = 0.38f + 0.62f * sqrt(clear)
                val r = cur.radiusPx * widthScale

                if (cur.hasPrev) {
                    val p0 = Offset(cur.prevX, cur.prevY)
                    val p1 = Offset(cur.x, cur.y)
                    // 3 concentric soft feathered DstOut passes = realistic melted-frost edge with zero allocation!
                    drawLine(
                        color = Color.White.copy(alpha = (0.24f * clear).coerceIn(0f, 1f)),
                        start = p0,
                        end = p1,
                        strokeWidth = r * 2.10f,
                        cap = StrokeCap.Round,
                        blendMode = BlendMode.DstOut
                    )
                    drawLine(
                        color = Color.White.copy(alpha = (0.56f * clear).coerceIn(0f, 1f)),
                        start = p0,
                        end = p1,
                        strokeWidth = r * 1.40f,
                        cap = StrokeCap.Round,
                        blendMode = BlendMode.DstOut
                    )
                    drawLine(
                        color = Color.White.copy(alpha = (0.96f * clear).coerceIn(0f, 1f)),
                        start = p0,
                        end = p1,
                        strokeWidth = r * 0.88f,
                        cap = StrokeCap.Round,
                        blendMode = BlendMode.DstOut
                    )
                } else {
                    val center = Offset(cur.x, cur.y)
                    drawCircle(
                        color = Color.White.copy(alpha = (0.26f * clear).coerceIn(0f, 1f)),
                        radius = r * 1.05f,
                        center = center,
                        blendMode = BlendMode.DstOut
                    )
                    drawCircle(
                        color = Color.White.copy(alpha = (0.58f * clear).coerceIn(0f, 1f)),
                        radius = r * 0.72f,
                        center = center,
                        blendMode = BlendMode.DstOut
                    )
                    drawCircle(
                        color = Color.White.copy(alpha = (0.96f * clear).coerceIn(0f, 1f)),
                        radius = r * 0.45f,
                        center = center,
                        blendMode = BlendMode.DstOut
                    )
                }
            }
        }

        // Keep glass directly beneath stationary held fingertips crystal-clear
        for (pt in activePts) {
            drawCircle(
                color = Color.White.copy(alpha = 0.28f),
                radius = fingerRadiusPx * 1.15f,
                center = pt,
                blendMode = BlendMode.DstOut
            )
            drawCircle(
                color = Color.White.copy(alpha = 0.62f),
                radius = fingerRadiusPx * 0.78f,
                center = pt,
                blendMode = BlendMode.DstOut
            )
            drawCircle(
                color = Color.White.copy(alpha = 0.96f),
                radius = fingerRadiusPx * 0.48f,
                center = pt,
                blendMode = BlendMode.DstOut
            )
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
            // Delicate wet-glass rim around active fingertip (lets the cleared frost shine through!)
            drawCircle(
                color = Color.White.copy(alpha = 0.14f),
                radius = 38f,
                center = pt,
                style = Stroke(width = 1.5f)
            )
            drawCircle(
                color = ringColor.copy(alpha = 0.62f),
                radius = 24f,
                center = pt,
                style = Stroke(width = 2.2f)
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
private fun rememberClockTime12h(): String {
    val context = LocalContext.current
    val formatter = remember { SimpleDateFormat("h:mm", Locale.getDefault()) }
    var timeText by remember { mutableStateOf(formatter.format(Date())) }

    DisposableEffect(context) {
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                timeText = formatter.format(Date())
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_TIME_TICK)
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
        }
        context.registerReceiver(receiver, filter)
        timeText = formatter.format(Date())
        onDispose {
            try {
                context.unregisterReceiver(receiver)
            } catch (_: Exception) {}
        }
    }
    return timeText
}

@Composable
private fun CutoutSafeAreaStrip(
    clockTime: String,
    battery: BatteryTelemetry,
    splitMode: LandscapeSplitMode,
    hapticsEnabled: Boolean,
    isMonitorActive: Boolean,
    accentColor: Color,
    onOpenMonitor: (() -> Unit)?,
    onCycleLayout: () -> Unit,
    onToggleHaptics: () -> Unit,
    stripWidth: androidx.compose.ui.unit.Dp
) {
    val batAccent = batteryAccentFor(battery)
    val shortPower = when {
        battery.isFull && battery.isCharging -> "FULL"
        battery.isCharging -> "CHG"
        else -> "BAT"
    }

    // Occupies the landscape camera-cutout safe area edge cleanly:
    // Top block (above center punch-hole): 12h Clock + Battery & Health
    // Center open gap: left clear for the camera punch-hole
    // Bottom block (below center punch-hole): Haptic On/Off Toggle
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.SpaceBetween,
        modifier = Modifier
            .width(stripWidth)
            .fillMaxHeight()
            .padding(vertical = 6.dp, horizontal = 2.dp)
    ) {
        // Top half (above punch-hole): Stacked 12h Time (Hour over Minute, bigger font) + Battery & Health
        val timeParts = clockTime.split(":")
        val hourText = timeParts.getOrElse(0) { clockTime }.padStart(2, '0')
        val minuteText = timeParts.getOrElse(1) { "00" }.padStart(2, '0')

        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(5.dp),
            modifier = Modifier.fillMaxWidth()
        ) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(11.dp))
                    .background(Color(0x66080E18))
                    .border(1.dp, Color.White.copy(alpha = 0.16f), RoundedCornerShape(11.dp))
                    .padding(vertical = 4.dp, horizontal = 2.dp)
            ) {
                Text(
                    text = hourText,
                    color = Color.White,
                    fontSize = 15.sp,
                    lineHeight = 16.sp,
                    fontWeight = FontWeight.ExtraBold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1,
                    softWrap = false
                )
                Text(
                    text = minuteText,
                    color = Color.White.copy(alpha = 0.80f),
                    fontSize = 15.sp,
                    lineHeight = 16.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1,
                    softWrap = false
                )
            }

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(2.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(Color(0x55080E18))
                    .border(
                        1.dp,
                        if (battery.isHealthWarning) Color(0x66FB7185) else batAccent.copy(alpha = 0.34f),
                        RoundedCornerShape(12.dp)
                    )
                    .padding(vertical = 6.dp, horizontal = 2.dp)
            ) {
                Icon(
                    imageVector = batteryIconFor(battery),
                    contentDescription = battery.stateLabel,
                    tint = batAccent,
                    modifier = Modifier.size(15.dp)
                )
                Text(
                    text = "${battery.percent}%",
                    color = Color.White,
                    fontSize = 9.5.sp,
                    fontWeight = FontWeight.Bold,
                    maxLines = 1
                )
                Text(
                    text = shortPower,
                    color = batAccent,
                    fontSize = 7.5.sp,
                    fontWeight = FontWeight.ExtraBold,
                    letterSpacing = 0.4.sp,
                    maxLines = 1
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(2.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(5.dp)
                            .clip(CircleShape)
                            .background(if (battery.isHealthWarning) Color(0xFFFB7185) else Color(0xFF34D399))
                    )
                    Text(
                        text = if (battery.tempC > 0f) "${battery.tempC.roundToInt()}°" else battery.healthLabel,
                        color = if (battery.isHealthWarning) Color(0xFFFB7185) else Color.White.copy(alpha = 0.72f),
                        fontSize = 8.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1
                    )
                }
            }
        }

        // Open center gap intentionally left clear for the camera punch-hole

        // Bottom half (below punch-hole): Monitor shortcut + Layout Ratio Cycle + Haptic On/Off Toggle
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp),
            modifier = Modifier.fillMaxWidth()
        ) {
            if (onOpenMonitor != null) {
                val monitorTint = if (isMonitorActive) Color(0xFF38BDF8) else Color.White.copy(alpha = 0.88f)
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(
                            if (isMonitorActive) Color(0xFF38BDF8).copy(alpha = 0.24f)
                            else Color(0x55080E18)
                        )
                        .border(
                            1.dp,
                            if (isMonitorActive) Color(0xFF38BDF8).copy(alpha = 0.72f)
                            else Color.White.copy(alpha = 0.18f),
                            RoundedCornerShape(12.dp)
                        )
                        .clickable(onClick = onOpenMonitor)
                        .padding(vertical = 5.dp, horizontal = 2.dp)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.DesktopWindows,
                        contentDescription = "Open Monitor",
                        tint = monitorTint,
                        modifier = Modifier.size(14.dp)
                    )
                    Text(
                        text = "MON",
                        color = monitorTint,
                        fontSize = 8.sp,
                        fontWeight = FontWeight.ExtraBold,
                        letterSpacing = 0.3.sp,
                        maxLines = 1
                    )
                }
            }

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(1.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(
                        if (splitMode != LandscapeSplitMode.SPLIT_70_30) accentColor.copy(alpha = 0.22f)
                        else Color(0x55080E18)
                    )
                    .border(
                        1.dp,
                        if (splitMode != LandscapeSplitMode.SPLIT_70_30) accentColor.copy(alpha = 0.65f)
                        else Color.White.copy(alpha = 0.18f),
                        RoundedCornerShape(12.dp)
                    )
                    .clickable(onClick = onCycleLayout)
                    .padding(vertical = 5.dp, horizontal = 2.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.SpaceDashboard,
                    contentDescription = "Cycle Layout (${splitMode.pillLabel})",
                    tint = if (splitMode != LandscapeSplitMode.SPLIT_70_30) accentColor else Color.White.copy(alpha = 0.85f),
                    modifier = Modifier.size(14.dp)
                )
                Text(
                    text = splitMode.shortTop,
                    color = Color.White,
                    fontSize = 8.5.sp,
                    lineHeight = 9.5.sp,
                    fontWeight = FontWeight.ExtraBold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1
                )
                Text(
                    text = splitMode.shortBottom,
                    color = if (splitMode != LandscapeSplitMode.SPLIT_70_30) accentColor else Color.White.copy(alpha = 0.65f),
                    fontSize = 8.5.sp,
                    lineHeight = 9.5.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1
                )
            }

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(2.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(
                        if (hapticsEnabled) accentColor.copy(alpha = 0.22f) else Color(0x55080E18)
                    )
                    .border(
                        1.dp,
                        if (hapticsEnabled) accentColor.copy(alpha = 0.65f) else Color.White.copy(alpha = 0.14f),
                        RoundedCornerShape(12.dp)
                    )
                    .clickable(onClick = onToggleHaptics)
                    .padding(vertical = 5.dp, horizontal = 2.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.Vibration,
                    contentDescription = if (hapticsEnabled) "Disable Haptics" else "Enable Haptics",
                    tint = if (hapticsEnabled) accentColor else Color.White.copy(alpha = 0.36f),
                    modifier = Modifier.size(14.dp)
                )
                Text(
                    text = if (hapticsEnabled) "ON" else "OFF",
                    color = if (hapticsEnabled) accentColor else Color.White.copy(alpha = 0.40f),
                    fontSize = 8.sp,
                    fontWeight = FontWeight.ExtraBold,
                    maxLines = 1
                )
            }
        }
    }
}

@Composable
private fun BatteryHealthPill(
    clockTime: String,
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
        Text(
            text = clockTime,
            color = Color.White,
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            fontFamily = FontFamily.Monospace,
            maxLines = 1
        )
        Text(
            text = "·",
            color = Color.White.copy(alpha = 0.45f),
            fontSize = 11.sp
        )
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
