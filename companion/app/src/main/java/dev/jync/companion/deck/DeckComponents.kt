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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.Remove
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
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
 * Full-screen Mac Deck tab view: monitor & Space-aware 3-column grid with
 * Tap (Smart Focus / Fullscreen), Swipe Down (Minimize), Swipe Up (Fullscreen), and Hold (Actions).
 */
@Composable
fun DeckTabScreen(
    isConnected: Boolean,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val haptics = remember(context) { TrackpadHaptics(context) }
    val apps by DeckStore.apps.collectAsState()
    var lastStatus by remember { mutableStateOf<String?>(null) }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }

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
                    text = "Mac Deck",
                    color = Color.White,
                    fontSize = 26.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = (-0.5).sp
                )
                Text(
                    text = lastStatus ?: if (!isConnected) {
                        "Connect your Mac to control pinned apps"
                    } else if (apps.isEmpty()) {
                        "Add apps in Mac Control Center → Deck"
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
                    lastStatus = DeckStore.performSmartTap(app)
                },
                onSwipeDown = { app ->
                    val msg = DeckStore.performSwipeDownMinimize(app)
                    if (msg.isNotEmpty()) lastStatus = msg
                },
                onSwipeUp = { app ->
                    lastStatus = DeckStore.performSwipeUpFullscreen(app)
                },
                onLongPress = { app ->
                    if (app.isRunning) actionTarget = app
                    else lastStatus = DeckStore.performSmartTap(app)
                },
                modifier = Modifier.weight(1f)
            )
        }

        Spacer(modifier = Modifier.height(6.dp))
        Text(
            text = "Tap = Smart Focus (again = Fullscreen) · Swipe ▼ = Minimize · Swipe ▲ = Fullscreen · Hold = More",
            color = Color.White.copy(alpha = 0.48f),
            fontSize = 11.sp,
            textAlign = TextAlign.Center,
            modifier = Modifier.fillMaxWidth()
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
 * Reusable 3-per-row smart Deck icon grid:
 * - Distinct Cyan Focused glow vs Green Open vs Orange Minimized vs Grey Closed
 * - Subtle D1/D2 display & FS fullscreen badges
 * - Tap = Smart Focus (switches to Space/Monitor preserving Fullscreen; toggles Fullscreen if already focused)
 * - Swipe Down on running icon = Minimize
 * - Swipe Up on running icon = Fullscreen toggle
 * - Long-Press = Full window actions menu (including Move to Next Display)
 */
@Composable
fun DeckIconGrid(
    apps: List<DeckApp>,
    compact: Boolean,
    haptics: TrackpadHaptics,
    onSmartTap: (DeckApp) -> Unit,
    onSwipeDown: (DeckApp) -> Unit,
    onSwipeUp: (DeckApp) -> Unit,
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
                onLongPress = { onLongPress(app) }
            )
        }
    }
}

@Composable
private fun DeckAppTile(
    app: DeckApp,
    compact: Boolean,
    greyscaleFilter: ColorFilter,
    haptics: TrackpadHaptics,
    onSmartTap: () -> Unit,
    onSwipeDown: () -> Unit,
    onSwipeUp: () -> Unit,
    onLongPress: () -> Unit
) {
    val scope = rememberCoroutineScope()
    var rawDragY by remember { mutableFloatStateOf(0f) }
    var activeSwipeDir by remember { mutableStateOf<Int>(0) } // -1 = up (FS), 1 = down (Min), 0 = none

    val animatedOffsetY by animateFloatAsState(
        targetValue = rawDragY,
        animationSpec = spring(dampingRatio = 0.72f, stiffness = 520f),
        label = "deckTileSwipeY"
    )

    val isFocused = app.isRunning && !app.isMinimized && app.isFrontmost
    val isMinimized = app.isRunning && app.isMinimized
    val isOpenBg = app.isRunning && !app.isMinimized && !app.isFrontmost

    val borderColor = when {
        activeSwipeDir == 1 -> DeckMinimizedOrange
        activeSwipeDir == -1 -> DeckFocusedCyan
        isFocused -> DeckFocusedCyan
        isMinimized -> DeckMinimizedOrange
        isOpenBg -> DeckOpenGreen
        else -> DeckClosedBorder
    }

    val bgTint = when {
        activeSwipeDir == 1 -> DeckMinimizedOrange.copy(alpha = 0.24f)
        activeSwipeDir == -1 -> DeckFocusedCyan.copy(alpha = 0.24f)
        isFocused -> DeckFocusedCyan.copy(alpha = 0.22f)
        isMinimized -> DeckMinimizedOrange.copy(alpha = 0.14f)
        isOpenBg -> DeckOpenGreen.copy(alpha = 0.14f)
        else -> Color.White.copy(alpha = 0.04f)
    }

    val borderWidth = when {
        isFocused || activeSwipeDir != 0 -> 2.5.dp
        app.isRunning -> 2.dp
        else -> 1.dp
    }
    val cornerRadius = if (compact) 14.dp else 18.dp

    val interactionModifier = if (app.isRunning) {
        Modifier.pointerInput(app.bundleId, app.isRunning, app.isMinimized, app.isFrontmost) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                val startPos = down.position
                var longPressFired = false
                var swipeDir = 0
                var movedBeyondTap = false

                val longPressJob: Job = scope.launch {
                    delay(460L)
                    if (!movedBeyondTap && swipeDir == 0) {
                        longPressFired = true
                        haptics.dragStart()
                        onLongPress()
                    }
                }

                try {
                    while (true) {
                        val event = awaitPointerEvent()
                        val change = event.changes.firstOrNull { it.id == down.id } ?: break
                        if (!change.pressed) {
                            longPressJob.cancel()
                            if (!longPressFired) {
                                when (swipeDir) {
                                    1 -> {
                                        haptics.dragStart()
                                        onSwipeDown()
                                    }
                                    -1 -> {
                                        haptics.gestureConfirm()
                                        onSwipeUp()
                                    }
                                    else -> if (!movedBeyondTap) {
                                        haptics.click()
                                        onSmartTap()
                                    }
                                }
                            }
                            break
                        }

                        val dx = change.position.x - startPos.x
                        val dy = change.position.y - startPos.y
                        val dist = hypot(dx, dy)

                        if (dist > 16f) {
                            movedBeyondTap = true
                            longPressJob.cancel()
                        }

                        // Detect intentional vertical swipe on a running icon
                        if (!longPressFired && abs(dy) > 22f && abs(dy) > abs(dx) * 1.15f) {
                            change.consume()
                            rawDragY = dy.coerceIn(-22f, 22f)
                            val nextDir = when {
                                dy >= 34f -> 1   // Swipe down -> Minimize
                                dy <= -34f -> -1 // Swipe up -> Fullscreen
                                else -> 0
                            }
                            if (nextDir != swipeDir && nextDir != 0) {
                                haptics.touchDown()
                            }
                            swipeDir = nextDir
                            activeSwipeDir = nextDir
                        }
                    }
                } finally {
                    longPressJob.cancel()
                    rawDragY = 0f
                    activeSwipeDir = 0
                }
            }
        }
    } else {
        // Closed tiles keep standard clickable so vertical drags pass freely to scroll the grid
        Modifier.clickable {
            haptics.click()
            onSmartTap()
        }
    }

    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        modifier = Modifier
            .graphicsLayer { translationY = animatedOffsetY }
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

            // Live swipe action feedback overlay (▼ Min / ▲ Full)
            if (activeSwipeDir != 0) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color(0xAA0A0D18))
                ) {
                    Text(
                        text = if (activeSwipeDir == 1) "▼ Min" else "▲ Full",
                        color = if (activeSwipeDir == 1) DeckMinimizedOrange else DeckFocusedCyan,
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
                text = if (isConnected) "No Mac Deck apps yet" else "Mac not connected",
                color = Color.White.copy(alpha = 0.80f),
                style = MaterialTheme.typography.titleSmall
            )
            Text(
                text = if (isConnected) {
                    "Open Jync Control Center on Mac → Deck to pin apps."
                } else {
                    "Connect via Wireless ADB to sync pinned Mac apps."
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
                    label = "Quit App on Mac",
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
    icon: androidx.compose.ui.graphics.vector.ImageVector,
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
