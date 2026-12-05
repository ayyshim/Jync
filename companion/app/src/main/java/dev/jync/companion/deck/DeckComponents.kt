package dev.jync.companion.deck

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.FullscreenExit
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.Remove
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.trackpad.TrackpadHaptics
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.hypot

val DeckFocusedCyan = Color(0xFF38BDF8)
val DeckOpenGreen = Color(0xFF34D399)
val DeckMinimizedOrange = Color(0xFFFBBF24)
val DeckClosedBorder = Color(0x26FFFFFF)

/**
 * Full-screen Mac Deck tab view: monitor-, Space-, and multi-window-aware 3-column grid.
 */
@Composable
fun DeckTabScreen(
    isConnected: Boolean,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val haptics = remember(context) { TrackpadHaptics(context) }
    val apps by DeckStore.apps.collectAsState()
    val peerOs by MuxServer.peerOs.collectAsState()
    var lastStatus by remember { mutableStateOf<String?>(null) }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }
    var windowPickerBundleId by remember { mutableStateOf<String?>(null) }

    val focusedName = apps.firstOrNull { it.isRunning && !it.isMinimized && it.isFrontmost }?.name
    val openCount = apps.count { it.isRunning && !it.isMinimized }
    val minCount = apps.count { it.isRunning && it.isMinimized }

    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(horizontal = 20.dp, vertical = 14.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Column {
                Text(
                    text = "Deck",
                    color = Color.White,
                    fontSize = 26.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = (-0.5).sp
                )
                Text(
                    text = lastStatus ?: if (!isConnected) {
                        "Connect your host to control pinned apps"
                    } else if (apps.isEmpty()) {
                        "Add apps in Jync Control Center → Deck"
                    } else {
                        val focusPart = if (focusedName != null) "Focused: $focusedName · " else ""
                        "$focusPart$openCount open · $minCount min"
                    },
                    color = Color.White.copy(alpha = 0.66f),
                    fontSize = 13.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }

        Spacer(modifier = Modifier.height(12.dp))

        DeckStateLegend(compact = false)

        Spacer(modifier = Modifier.height(12.dp))

        if (apps.isEmpty()) {
            DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
        } else {
            DeckIconGrid(
                apps = apps,
                compact = false,
                haptics = haptics,
                onSmartTap = { app ->
                    if (app.windows.size > 1) {
                        windowPickerBundleId = app.bundleId
                    } else {
                        lastStatus = DeckStore.performSmartTap(app)
                    }
                },
                onSwipeDown = { app ->
                    val msg = DeckStore.performSwipeDownMinimize(app)
                    if (msg.isNotEmpty()) lastStatus = msg
                },
                onSwipeUp = { app ->
                    lastStatus = DeckStore.performSwipeUpFullscreen(app)
                },
                onSwipeLeft = { app ->
                    val msg = DeckStore.performSwipeLeftDisplay(app)
                    if (msg.isNotEmpty()) lastStatus = msg
                },
                onSwipeRight = { app ->
                    val msg = DeckStore.performSwipeRightDisplay(app)
                    if (msg.isNotEmpty()) lastStatus = msg
                },
                onLongPress = { app ->
                    if (app.windows.size > 1) {
                        windowPickerBundleId = app.bundleId
                    } else if (app.isRunning) {
                        actionTarget = app
                    } else {
                        lastStatus = DeckStore.performSmartTap(app)
                    }
                },
                modifier = Modifier.weight(1f)
            )
        }

        Spacer(modifier = Modifier.height(6.dp))
        Text(
            text = if (peerOs.isLinuxLike) {
                "Tap = Focus · ▲ Full · ▼ Hide · ◀/▶ Move Mon/WS · Hold = More"
            } else {
                "Tap = Focus · ▲ Full · ▼ Min · ◀/▶ Move Display · Hold = More"
            },
            color = Color.White.copy(alpha = 0.48f),
            fontSize = 11.sp,
            textAlign = TextAlign.Center,
            modifier = Modifier.fillMaxWidth()
        )
    }

    windowPickerBundleId?.let { bundleId ->
        DeckWindowPickerDialog(
            bundleId = bundleId,
            haptics = haptics,
            onDismiss = { windowPickerBundleId = null },
            onStatus = { lastStatus = it }
        )
    }

    actionTarget?.let { target ->
        DeckWindowActionDialog(
            app = target,
            onDismiss = { actionTarget = null },
            onAction = { action, label ->
                haptics.click()
                DeckStore.sendAction(target.bundleId, action)
                lastStatus = "$label · ${target.name}"
                actionTarget = null
            }
        )
    }
}

@Composable
fun DeckStateLegend(
    compact: Boolean,
    modifier: Modifier = Modifier
) {
    Row(
        modifier = modifier,
        horizontalArrangement = Arrangement.spacedBy(if (compact) 7.dp else 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        LegendDot(color = DeckFocusedCyan, label = if (compact) "Act" else "Focused", compact = compact)
        LegendDot(color = DeckOpenGreen, label = if (compact) "Open" else "Open", compact = compact)
        LegendDot(color = DeckMinimizedOrange, label = if (compact) "Min" else "Minimized", compact = compact)
        if (!compact) {
            LegendDot(color = Color.White.copy(alpha = 0.35f), label = "Closed", compact = false)
        }
    }
}

@Composable
private fun LegendDot(color: Color, label: String, compact: Boolean) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(
            modifier = Modifier
                .size(if (compact) 6.dp else 8.dp)
                .clip(CircleShape)
                .background(color)
        )
        Text(
            text = label,
            color = Color.White.copy(alpha = 0.72f),
            fontSize = if (compact) 9.5.sp else 11.sp,
            fontWeight = FontWeight.Medium,
            maxLines = 1
        )
    }
}

/**
 * Reusable smart Deck icon grid (3 columns compact, 6 columns expanded 90%).
 */
@Composable
fun DeckIconGrid(
    apps: List<DeckApp>,
    compact: Boolean,
    haptics: TrackpadHaptics,
    onSmartTap: (DeckApp) -> Unit,
    onSwipeDown: (DeckApp) -> Unit,
    onSwipeUp: (DeckApp) -> Unit,
    onSwipeLeft: (DeckApp) -> Unit = {},
    onSwipeRight: (DeckApp) -> Unit = {},
    onLongPress: (DeckApp) -> Unit,
    modifier: Modifier = Modifier,
    columns: Int = 3
) {
    val greyscaleFilter = remember {
        ColorFilter.colorMatrix(ColorMatrix().apply { setToSaturation(0f) })
    }

    LazyVerticalGrid(
        columns = GridCells.Fixed(columns),
        modifier = modifier.fillMaxWidth(),
        contentPadding = PaddingValues(vertical = if (compact) 4.dp else 6.dp),
        horizontalArrangement = Arrangement.spacedBy(if (compact) 6.dp else 12.dp),
        verticalArrangement = Arrangement.spacedBy(if (compact) 8.dp else 14.dp)
    ) {
        items(apps, key = { it.bundleId }) { app ->
            DeckAppTile(
                app = app,
                compact = compact,
                greyscaleFilter = greyscaleFilter,
                haptics = haptics,
                onSmartTap = { onSmartTap(app) },
                onSwipeDown = { onSwipeDown(app) },
                onSwipeUp = { onSwipeUp(app) },
                onSwipeLeft = { onSwipeLeft(app) },
                onSwipeRight = { onSwipeRight(app) },
                onLongPress = { onLongPress(app) }
            )
        }
    }
}

private enum class TileSwipeDir { NONE, UP, DOWN, LEFT, RIGHT }

@Composable
private fun DeckAppTile(
    app: DeckApp,
    compact: Boolean,
    greyscaleFilter: ColorFilter,
    haptics: TrackpadHaptics,
    onSmartTap: () -> Unit,
    onSwipeDown: () -> Unit,
    onSwipeUp: () -> Unit,
    onSwipeLeft: () -> Unit,
    onSwipeRight: () -> Unit,
    onLongPress: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    val currentApp by rememberUpdatedState(app)
    val peerOs by MuxServer.peerOs.collectAsState()
    val currentPeerOs by rememberUpdatedState(peerOs)
    val currentOnSmartTap by rememberUpdatedState(onSmartTap)
    val currentOnSwipeDown by rememberUpdatedState(onSwipeDown)
    val currentOnSwipeUp by rememberUpdatedState(onSwipeUp)
    val currentOnSwipeLeft by rememberUpdatedState(onSwipeLeft)
    val currentOnSwipeRight by rememberUpdatedState(onSwipeRight)
    val currentOnLongPress by rememberUpdatedState(onLongPress)

    var rawDragX by remember { mutableFloatStateOf(0f) }
    var rawDragY by remember { mutableFloatStateOf(0f) }
    var isPressed by remember { mutableStateOf(false) }
    var activeSwipeDir by remember { mutableStateOf(TileSwipeDir.NONE) }

    val pressScale by animateFloatAsState(
        targetValue = if (isPressed && activeSwipeDir == TileSwipeDir.NONE) 0.92f else 1f,
        animationSpec = spring(dampingRatio = 0.7f, stiffness = 820f),
        label = "deckTilePressScale"
    )
    val animatedOffsetX by animateFloatAsState(
        targetValue = rawDragX,
        animationSpec = spring(dampingRatio = 0.72f, stiffness = 560f),
        label = "deckTileSwipeX"
    )
    val animatedOffsetY by animateFloatAsState(
        targetValue = rawDragY,
        animationSpec = spring(dampingRatio = 0.72f, stiffness = 560f),
        label = "deckTileSwipeY"
    )

    val isFocused = app.isRunning && !app.isMinimized && app.isFrontmost
    val isMinimized = app.isRunning && app.isMinimized
    val isOpenBg = app.isRunning && !app.isMinimized && !app.isFrontmost
    val displayMovePurple = Color(0xFFC084FC)

    val borderColor = when {
        activeSwipeDir == TileSwipeDir.DOWN -> DeckMinimizedOrange
        activeSwipeDir == TileSwipeDir.UP -> DeckFocusedCyan
        activeSwipeDir == TileSwipeDir.LEFT || activeSwipeDir == TileSwipeDir.RIGHT -> displayMovePurple
        isFocused -> DeckFocusedCyan
        isMinimized -> DeckMinimizedOrange
        isOpenBg -> DeckOpenGreen
        else -> DeckClosedBorder
    }

    val bgTint = when {
        activeSwipeDir == TileSwipeDir.DOWN -> DeckMinimizedOrange.copy(alpha = 0.24f)
        activeSwipeDir == TileSwipeDir.UP -> DeckFocusedCyan.copy(alpha = 0.24f)
        activeSwipeDir == TileSwipeDir.LEFT || activeSwipeDir == TileSwipeDir.RIGHT -> displayMovePurple.copy(alpha = 0.24f)
        isPressed -> Color.White.copy(alpha = 0.16f)
        isFocused -> DeckFocusedCyan.copy(alpha = 0.22f)
        isMinimized -> DeckMinimizedOrange.copy(alpha = 0.14f)
        isOpenBg -> DeckOpenGreen.copy(alpha = 0.14f)
        else -> Color.White.copy(alpha = 0.04f)
    }

    val borderWidth = when {
        isFocused || activeSwipeDir != TileSwipeDir.NONE -> 2.5.dp
        app.isRunning -> 2.dp
        else -> 1.dp
    }
    val cornerRadius = if (compact) 14.dp else 18.dp

    val longPressCancelSlopPx = with(density) { 14.dp.toPx() }
    val swipeLockSlopPx = with(density) { 14.dp.toPx() }
    val swipeCommitPx = with(density) { 26.dp.toPx() }
    val tapMaxDriftPx = with(density) { 28.dp.toPx() }
    val maxVisualOffsetPx = with(density) { 10.dp.toPx() }

    // Key pointerInput ONLY on bundleId (never on live state flags like isFrontmost/isRunning)
    // so live macOS Deck broadcasts never cancel an in-flight tap or swipe!
    val interactionModifier = Modifier.pointerInput(app.bundleId) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            val startPos = down.position
            val runningAtDown = currentApp.isRunning
            isPressed = true
            var longPressFired = false
            var swipeDir = TileSwipeDir.NONE
            var maxDist = 0f
            var lockedAxis = 0 // 0 = undecided, 1 = vertical, 2 = horizontal

            val longPressJob: Job? = if (runningAtDown) {
                scope.launch {
                    delay(430L)
                    if (maxDist < longPressCancelSlopPx && swipeDir == TileSwipeDir.NONE) {
                        longPressFired = true
                        haptics.dragStart()
                        currentOnLongPress()
                    }
                }
            } else {
                null
            }

            try {
                while (true) {
                    val event = awaitPointerEvent()
                    val change = event.changes.firstOrNull { it.id == down.id } ?: break
                    if (!change.pressed) {
                        longPressJob?.cancel()
                        if (!longPressFired) {
                            when (swipeDir) {
                                TileSwipeDir.DOWN -> {
                                    haptics.dragStart()
                                    currentOnSwipeDown()
                                }
                                TileSwipeDir.UP -> {
                                    haptics.gestureConfirm()
                                    currentOnSwipeUp()
                                }
                                TileSwipeDir.LEFT -> {
                                    haptics.gestureConfirm()
                                    currentOnSwipeLeft()
                                }
                                TileSwipeDir.RIGHT -> {
                                    haptics.gestureConfirm()
                                    currentOnSwipeRight()
                                }
                                TileSwipeDir.NONE -> {
                                    // Zero dead-zone: if no swipe was committed and finger didn't scroll away, fire tap!
                                    if (maxDist < tapMaxDriftPx) {
                                        haptics.click()
                                        currentOnSmartTap()
                                    }
                                }
                            }
                        }
                        break
                    }

                    val dx = change.position.x - startPos.x
                    val dy = change.position.y - startPos.y
                    val dist = hypot(dx, dy)
                    if (dist > maxDist) maxDist = dist

                    if (maxDist >= longPressCancelSlopPx) {
                        longPressJob?.cancel()
                    }

                    val liveApp = currentApp
                    val allowHorizontalSwipe = liveApp.displayCount > 1 || currentPeerOs.isLinuxLike
                    if (liveApp.isRunning && !longPressFired && dist > swipeLockSlopPx) {
                        if (lockedAxis == 0) {
                            lockedAxis = if (abs(dx) > abs(dy) * 1.15f && allowHorizontalSwipe) {
                                2 // Horizontal -> Move across monitors (or workspaces on Linux)
                            } else if (abs(dy) > abs(dx) * 1.15f) {
                                1 // Vertical -> Fullscreen / Minimize
                            } else {
                                0
                            }
                        }

                        if (lockedAxis == 1) {
                            change.consume()
                            rawDragX = 0f
                            rawDragY = (dy * 0.45f).coerceIn(-maxVisualOffsetPx, maxVisualOffsetPx)
                            val nextDir = when {
                                dy >= swipeCommitPx -> TileSwipeDir.DOWN
                                dy <= -swipeCommitPx -> TileSwipeDir.UP
                                else -> TileSwipeDir.NONE
                            }
                            if (nextDir != swipeDir && nextDir != TileSwipeDir.NONE) {
                                haptics.touchDown()
                            }
                            swipeDir = nextDir
                            activeSwipeDir = nextDir
                        } else if (lockedAxis == 2) {
                            change.consume()
                            rawDragY = 0f
                            rawDragX = (dx * 0.45f).coerceIn(-maxVisualOffsetPx, maxVisualOffsetPx)
                            val nextDir = when {
                                dx <= -swipeCommitPx -> TileSwipeDir.LEFT
                                dx >= swipeCommitPx -> TileSwipeDir.RIGHT
                                else -> TileSwipeDir.NONE
                            }
                            if (nextDir != swipeDir && nextDir != TileSwipeDir.NONE) {
                                haptics.touchDown()
                            }
                            swipeDir = nextDir
                            activeSwipeDir = nextDir
                        }
                    }
                }
            } finally {
                longPressJob?.cancel()
                isPressed = false
                rawDragX = 0f
                rawDragY = 0f
                activeSwipeDir = TileSwipeDir.NONE
            }
        }
    }

    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        modifier = Modifier
            .graphicsLayer {
                scaleX = pressScale
                scaleY = pressScale
                translationX = animatedOffsetX
                translationY = animatedOffsetY
            }
            .clip(RoundedCornerShape(cornerRadius))
            .then(interactionModifier)
            .padding(vertical = if (compact) 2.dp else 4.dp)
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(1f)
                .clip(RoundedCornerShape(cornerRadius))
                .background(bgTint)
                .border(borderWidth, borderColor, RoundedCornerShape(cornerRadius))
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .fillMaxSize()
                    .padding(if (compact) 8.dp else 13.dp)
            ) {
                if (app.iconBitmap != null) {
                    Image(
                        bitmap = app.iconBitmap,
                        contentDescription = app.name,
                        contentScale = ContentScale.Fit,
                        colorFilter = if (app.isRunning) null else greyscaleFilter,
                        modifier = Modifier
                            .fillMaxSize()
                            .alpha(if (app.isRunning) 1f else 0.48f)
                    )
                } else {
                    val initials = app.name.split(" ")
                        .take(2)
                        .mapNotNull { it.firstOrNull()?.uppercaseChar() }
                        .joinToString("")
                        .ifEmpty { app.name.take(2).uppercase() }
                    Text(
                        text = initials,
                        color = Color.White.copy(alpha = if (app.isRunning) 0.95f else 0.45f),
                        fontSize = if (compact) 13.sp else 18.sp,
                        fontWeight = FontWeight.Bold
                    )
                }
            }

            // Top-left Display badge (D1 / D2) when Mac has multiple monitors
            if (app.isRunning && app.displayCount > 1 && app.displayIndex != null) {
                Box(
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .padding(if (compact) 3.dp else 5.dp)
                        .clip(RoundedCornerShape(5.dp))
                        .background(Color(0xCC0A0D18))
                        .padding(horizontal = if (compact) 3.dp else 4.dp, vertical = 1.dp)
                ) {
                    Text(
                        text = "D${app.displayIndex}",
                        color = Color.White.copy(alpha = 0.90f),
                        fontSize = if (compact) 7.5.sp else 9.sp,
                        fontWeight = FontWeight.Bold,
                        fontFamily = FontFamily.Monospace
                    )
                }
            }

            // Top-right Fullscreen (FS) or Focused dot indicator
            if (app.isRunning && !app.isMinimized) {
                if (app.isFullscreen) {
                    Box(
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .padding(if (compact) 3.dp else 5.dp)
                            .clip(RoundedCornerShape(5.dp))
                            .background(if (isFocused) DeckFocusedCyan else DeckOpenGreen)
                            .padding(horizontal = if (compact) 3.dp else 4.dp, vertical = 1.dp)
                    ) {
                        Text(
                            text = "FS",
                            color = Color(0xFF061019),
                            fontSize = if (compact) 7.sp else 8.5.sp,
                            fontWeight = FontWeight.ExtraBold
                        )
                    }
                } else if (isFocused) {
                    Box(
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .padding(if (compact) 5.dp else 7.dp)
                            .size(if (compact) 6.dp else 8.dp)
                            .clip(CircleShape)
                            .background(DeckFocusedCyan)
                    )
                }
            }

            // Bottom-right multi-window / multi-instance count badge (×2, ×3, ...)
            if (app.isRunning && app.windows.size > 1) {
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(if (compact) 3.dp else 5.dp)
                        .clip(RoundedCornerShape(6.dp))
                        .background(Color(0xDD111827))
                        .border(1.dp, Color.White.copy(alpha = 0.28f), RoundedCornerShape(6.dp))
                        .padding(horizontal = if (compact) 4.dp else 5.dp, vertical = 1.dp)
                ) {
                    Text(
                        text = "×${app.windows.size}",
                        color = Color.White,
                        fontSize = if (compact) 7.5.sp else 9.sp,
                        fontWeight = FontWeight.ExtraBold
                    )
                }
            }

            // Live 4-way swipe action feedback overlay (OS-aware for macOS vs Omarchy/Hyprland)
            if (activeSwipeDir != TileSwipeDir.NONE) {
                val isLinux = peerOs.isLinuxLike
                val (overlayLabel, overlayColor) = when (activeSwipeDir) {
                    TileSwipeDir.DOWN -> {
                        val lbl = if (isLinux) (if (app.isMinimized) "▼ Show" else "▼ Hide") else "▼ Min"
                        lbl to DeckMinimizedOrange
                    }
                    TileSwipeDir.UP -> "▲ Full" to DeckFocusedCyan
                    TileSwipeDir.LEFT -> {
                        val dest = if (isLinux && app.displayCount <= 1) {
                            "◀ WS−"
                        } else {
                            app.displayIndex?.let { if (it > 1) "◀ D${it - 1}" else "◀ D1" } ?: "◀ Left"
                        }
                        dest to displayMovePurple
                    }
                    TileSwipeDir.RIGHT -> {
                        val dest = if (isLinux && app.displayCount <= 1) {
                            "WS+ ▶"
                        } else {
                            app.displayIndex?.let {
                                if (it < app.displayCount) "D${it + 1} ▶" else "D${app.displayCount} ▶"
                            } ?: "Right ▶"
                        }
                        dest to displayMovePurple
                    }
                    TileSwipeDir.NONE -> "" to Color.White
                }
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color(0xBB0A0D18))
                ) {
                    Text(
                        text = overlayLabel,
                        color = overlayColor,
                        fontSize = if (compact) 10.sp else 12.sp,
                        fontWeight = FontWeight.ExtraBold
                    )
                }
            }
        }

        Spacer(modifier = Modifier.height(if (compact) 3.dp else 5.dp))

        Text(
            text = app.name,
            color = when {
                isFocused -> DeckFocusedCyan
                app.isRunning -> Color.White.copy(alpha = 0.92f)
                else -> Color.White.copy(alpha = 0.46f)
            },
            fontSize = if (compact) 9.5.sp else 11.5.sp,
            fontWeight = if (isFocused) FontWeight.Bold else if (app.isRunning) FontWeight.SemiBold else FontWeight.Normal,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.Center
        )
    }
}

/**
 * Sleek live-updating Window / Instance Switcher for multi-window Mac apps.
 * Tap any row for Smart Focus (or Toggle Fullscreen if focused), or tap inline quick icons
 * for Fullscreen, Maximize, Minimize/Restore, Move Display, and Close Window.
 */
@Composable
fun DeckWindowPickerDialog(
    bundleId: String,
    haptics: TrackpadHaptics,
    onDismiss: () -> Unit,
    onStatus: (String) -> Unit
) {
    val allApps by DeckStore.apps.collectAsState()
    val app = allApps.firstOrNull { it.bundleId == bundleId }

    LaunchedEffect(app == null || !app.isRunning) {
        if (app == null || !app.isRunning) {
            onDismiss()
        }
    }
    if (app == null || !app.isRunning) return

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth(0.88f)
                .clip(RoundedCornerShape(24.dp))
                .background(Color(0xF5131024))
                .border(1.dp, Color.White.copy(alpha = 0.18f), RoundedCornerShape(24.dp))
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            // Header: App icon + title + window count + Quit All + Close
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    if (app.iconBitmap != null) {
                        Image(
                            bitmap = app.iconBitmap,
                            contentDescription = app.name,
                            modifier = Modifier
                                .size(34.dp)
                                .clip(RoundedCornerShape(9.dp))
                        )
                    }
                    Column {
                        Text(
                            text = app.name,
                            color = Color.White,
                            fontSize = 16.sp,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Text(
                            text = "${app.windows.size} windows · Tap row to focus or toggle fullscreen",
                            color = Color.White.copy(alpha = 0.56f),
                            fontSize = 11.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color(0x28F43F5E))
                            .border(1.dp, Color(0x55F43F5E), CircleShape)
                            .clickable {
                                haptics.dragStart()
                                DeckStore.sendAction(app.bundleId, "quit")
                                onStatus("Quit ${app.name}")
                                onDismiss()
                            }
                            .padding(horizontal = 10.dp, vertical = 5.dp)
                    ) {
                        Text(
                            text = "Quit All",
                            color = Color(0xFFFB7185),
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold
                        )
                    }

                    IconButton(
                        onClick = {
                            haptics.click()
                            onDismiss()
                        },
                        modifier = Modifier.size(30.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Close,
                            contentDescription = "Close Picker",
                            tint = Color.White.copy(alpha = 0.8f),
                            modifier = Modifier.size(18.dp)
                        )
                    }
                }
            }

            HorizontalDivider(color = Color.White.copy(alpha = 0.10f))

            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 260.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                items(app.windows, key = { it.windowId }) { win ->
                    val stateColor = when {
                        win.isMinimized -> DeckMinimizedOrange
                        win.isFocused -> DeckFocusedCyan
                        else -> DeckOpenGreen
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(15.dp))
                            .background(
                                if (win.isFocused) DeckFocusedCyan.copy(alpha = 0.14f)
                                else Color.White.copy(alpha = 0.06f)
                            )
                            .border(
                                width = if (win.isFocused) 1.5.dp else 1.dp,
                                color = stateColor.copy(alpha = if (win.isFocused) 0.70f else 0.35f),
                                shape = RoundedCornerShape(15.dp)
                            )
                            .clickable {
                                haptics.click()
                                onStatus(DeckStore.performWindowSmartTap(app, win))
                                onDismiss()
                            }
                            .padding(horizontal = 12.dp, vertical = 10.dp)
                    ) {
                        // State dot
                        Box(
                            modifier = Modifier
                                .size(9.dp)
                                .clip(CircleShape)
                                .background(stateColor)
                        )

                        // Window Title + State Badges
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(3.dp)
                        ) {
                            Text(
                                text = win.title,
                                color = Color.White,
                                fontSize = 13.sp,
                                fontWeight = if (win.isFocused) FontWeight.Bold else FontWeight.SemiBold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                val statusWord = when {
                                    win.isMinimized -> "Minimized"
                                    win.isFocused -> "Focused"
                                    else -> "Open"
                                }
                                MiniTag(text = statusWord, tint = stateColor)
                                if (win.isFullscreen) {
                                    MiniTag(text = "FS", tint = DeckFocusedCyan)
                                }
                                if (app.displayCount > 1 && win.displayIndex != null) {
                                    MiniTag(text = "D${win.displayIndex}", tint = Color(0xFFC084FC))
                                }
                                if (win.isOnOtherSpace && !win.isFullscreen) {
                                    MiniTag(text = "Other Space", tint = Color(0xFF94A3B8))
                                }
                            }
                        }

                        // Inline 1-tap per-window action icons
                        Row(horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                            WindowActionIcon(
                                icon = if (win.isFullscreen) Icons.Rounded.FullscreenExit else Icons.Rounded.Fullscreen,
                                contentDescription = "Toggle Fullscreen",
                                tint = DeckOpenGreen
                            ) {
                                haptics.gestureConfirm()
                                onStatus(DeckStore.performWindowAction(app, win, "toggleFullscreen", "Fullscreen"))
                            }

                            WindowActionIcon(
                                icon = Icons.Rounded.OpenInFull,
                                contentDescription = "Maximize",
                                tint = Color(0xFF60A5FA)
                            ) {
                                haptics.click()
                                onStatus(DeckStore.performWindowAction(app, win, "maximize", "Maximized"))
                            }

                            WindowActionIcon(
                                icon = if (win.isMinimized) Icons.Rounded.Visibility else Icons.Rounded.Remove,
                                contentDescription = if (win.isMinimized) "Restore" else "Minimize",
                                tint = DeckMinimizedOrange
                            ) {
                                haptics.dragStart()
                                val act = if (win.isMinimized) "focus" else "minimize"
                                val lbl = if (win.isMinimized) "Restored" else "Minimized"
                                onStatus(DeckStore.performWindowAction(app, win, act, lbl))
                            }

                            if (app.displayCount > 1) {
                                WindowActionIcon(
                                    icon = Icons.Rounded.DesktopWindows,
                                    contentDescription = "Move Display",
                                    tint = Color(0xFFC084FC)
                                ) {
                                    haptics.click()
                                    onStatus(DeckStore.performWindowAction(app, win, "moveToNextDisplay", "Moved display"))
                                }
                            }

                            WindowActionIcon(
                                icon = Icons.Rounded.Close,
                                contentDescription = "Close Window",
                                tint = Color(0xFFFB7185)
                            ) {
                                haptics.dragStart()
                                onStatus(DeckStore.performWindowAction(app, win, "closeWindow", "Closed"))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun MiniTag(text: String, tint: Color) {
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(5.dp))
            .background(tint.copy(alpha = 0.18f))
            .padding(horizontal = 5.dp, vertical = 1.dp)
    ) {
        Text(
            text = text,
            color = tint,
            fontSize = 9.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1
        )
    }
}

@Composable
private fun WindowActionIcon(
    icon: ImageVector,
    contentDescription: String,
    tint: Color,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(30.dp)
            .clip(RoundedCornerShape(9.dp))
            .background(tint.copy(alpha = 0.14f))
            .border(1.dp, tint.copy(alpha = 0.30f), RoundedCornerShape(9.dp))
            .clickable(onClick = onClick)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = tint,
            modifier = Modifier.size(16.dp)
        )
    }
}

@Composable
fun DeckEmptyState(
    isConnected: Boolean,
    modifier: Modifier = Modifier
) {
    Box(
        modifier = modifier.fillMaxWidth(),
        contentAlignment = Alignment.Center
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier.padding(20.dp)
        ) {
            Icon(
                imageVector = Icons.Rounded.Apps,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.35f),
                modifier = Modifier.size(34.dp)
            )
            Text(
                text = if (isConnected) "No Deck apps yet" else "Host not connected",
                color = Color.White.copy(alpha = 0.80f),
                style = MaterialTheme.typography.titleSmall
            )
            Text(
                text = if (isConnected) {
                    "Open Jync Control Center → Deck to pin apps."
                } else {
                    "Connect via Wireless ADB to sync pinned desktop apps."
                },
                color = Color.White.copy(alpha = 0.50f),
                fontSize = 12.sp,
                textAlign = TextAlign.Center
            )
        }
    }
}

@Composable
fun DeckWindowActionDialog(
    app: DeckApp,
    onDismiss: () -> Unit,
    onAction: (action: String, label: String) -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = Color(0xFF17132A),
        titleContentColor = Color.White,
        textContentColor = Color.White.copy(alpha = 0.85f),
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(app.name, fontWeight = FontWeight.Bold)
                Spacer(modifier = Modifier.width(8.dp))
                val stateColor = when {
                    app.isMinimized -> DeckMinimizedOrange
                    app.isFrontmost -> DeckFocusedCyan
                    else -> DeckOpenGreen
                }
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(stateColor)
                )
                if (app.displayCount > 1 && app.displayIndex != null) {
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        text = "Display ${app.displayIndex}",
                        color = Color.White.copy(alpha = 0.6f),
                        fontSize = 12.sp
                    )
                }
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                DeckDialogActionRow(
                    icon = Icons.Rounded.Visibility,
                    label = "Focus / Switch Space",
                    tint = DeckFocusedCyan
                ) { onAction("focus", "Focused") }

                DeckDialogActionRow(
                    icon = Icons.Rounded.Fullscreen,
                    label = if (app.isFullscreen) "Exit Fullscreen" else "Toggle Fullscreen",
                    tint = DeckOpenGreen
                ) { onAction("toggleFullscreen", "Toggled fullscreen") }

                DeckDialogActionRow(
                    icon = Icons.Rounded.OpenInFull,
                    label = "Maximize / Zoom Window",
                    tint = Color(0xFF60A5FA)
                ) { onAction("maximize", "Maximized") }

                if (app.displayCount > 1) {
                    DeckDialogActionRow(
                        icon = Icons.Rounded.DesktopWindows,
                        label = "Move to Next Display",
                        tint = Color(0xFFC084FC)
                    ) { onAction("moveToNextDisplay", "Moved display") }
                }

                DeckDialogActionRow(
                    icon = Icons.Rounded.Remove,
                    label = if (app.isMinimized) "Restore from Dock" else "Minimize",
                    tint = DeckMinimizedOrange
                ) {
                    if (app.isMinimized) onAction("focus", "Restored")
                    else onAction("minimize", "Minimized")
                }

                DeckDialogActionRow(
                    icon = Icons.Rounded.Close,
                    label = "Quit App on Host",
                    tint = Color(0xFFF43F5E)
                ) { onAction("quit", "Quit") }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel", color = Color.White.copy(alpha = 0.7f))
            }
        }
    )
}

@Composable
private fun DeckDialogActionRow(
    icon: ImageVector,
    label: String,
    tint: Color,
    onClick: () -> Unit
) {
    TextButton(
        onClick = onClick,
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Icon(imageVector = icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
            Text(text = label, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.Medium)
        }
    }
}
