package dev.jync.companion.deck

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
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
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.Remove
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

val DeckOpenGreen = Color(0xFF34D399)
val DeckMinimizedOrange = Color(0xFFFBBF24)
val DeckClosedBorder = Color(0x26FFFFFF)

/**
 * Full-screen Mac Deck tab view: airy, non-boxy header + status border legend + 3-column icon grid.
 */
@Composable
fun DeckTabScreen(
    isConnected: Boolean,
    modifier: Modifier = Modifier
) {
    val apps by DeckStore.apps.collectAsState()
    var lastStatus by remember { mutableStateOf<String?>(null) }
    var actionTarget by remember { mutableStateOf<DeckApp?>(null) }

    val runningCount = apps.count { it.isRunning && !it.isMinimized }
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
                        "$runningCount opened · $minCount minimized · ${apps.size} pinned"
                    },
                    color = Color.White.copy(alpha = 0.62f),
                    fontSize = 13.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }

        Spacer(modifier = Modifier.height(14.dp))

        DeckStateLegend(compact = false)

        Spacer(modifier = Modifier.height(14.dp))

        if (apps.isEmpty()) {
            DeckEmptyState(isConnected = isConnected, modifier = Modifier.weight(1f))
        } else {
            DeckIconGrid(
                apps = apps,
                compact = false,
                onTap = { app ->
                    lastStatus = DeckStore.performPrimaryTap(app)
                },
                onLongPress = { app ->
                    if (app.isRunning) {
                        actionTarget = app
                    } else {
                        lastStatus = DeckStore.performPrimaryTap(app)
                    }
                },
                modifier = Modifier.weight(1f)
            )
        }

        Spacer(modifier = Modifier.height(8.dp))
        Text(
            text = "Tap green to toggle fullscreen · Tap orange to restore · Hold running app to minimize or maximize",
            color = Color.White.copy(alpha = 0.45f),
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
        modifier = modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(if (compact) 8.dp else 14.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        LegendDot(color = DeckOpenGreen, label = if (compact) "Open" else "Opened · Fullscreen", compact = compact)
        LegendDot(color = DeckMinimizedOrange, label = if (compact) "Min" else "Minimized · Restore", compact = compact)
        if (!compact) {
            LegendDot(color = Color.White.copy(alpha = 0.35f), label = "Closed · Launch", compact = false)
        }
    }
}

@Composable
private fun LegendDot(color: Color, label: String, compact: Boolean) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
        Box(
            modifier = Modifier
                .size(if (compact) 7.dp else 8.dp)
                .clip(CircleShape)
                .background(color)
        )
        Text(
            text = label,
            color = Color.White.copy(alpha = 0.68f),
            fontSize = if (compact) 10.sp else 11.sp,
            fontWeight = FontWeight.Medium,
            maxLines = 1
        )
    }
}

/**
 * Reusable 3-per-row Deck icon grid used across:
 * 1. Dedicated Deck tab
 * 2. Portrait Trackpad press-and-hold Deck overlay
 * 3. Landscape Trackpad 30% right-hand Deck rail
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun DeckIconGrid(
    apps: List<DeckApp>,
    compact: Boolean,
    onTap: (DeckApp) -> Unit,
    onLongPress: (DeckApp) -> Unit,
    modifier: Modifier = Modifier
) {
    val haptic = LocalHapticFeedback.current
    val greyscaleFilter = remember {
        ColorFilter.colorMatrix(ColorMatrix().apply { setToSaturation(0f) })
    }

    LazyVerticalGrid(
        columns = GridCells.Fixed(3),
        modifier = modifier.fillMaxWidth(),
        contentPadding = PaddingValues(vertical = if (compact) 4.dp else 6.dp),
        horizontalArrangement = Arrangement.spacedBy(if (compact) 6.dp else 12.dp),
        verticalArrangement = Arrangement.spacedBy(if (compact) 8.dp else 14.dp)
    ) {
        items(apps, key = { it.bundleId }) { app ->
            val borderColor = when {
                !app.isRunning -> DeckClosedBorder
                app.isMinimized -> DeckMinimizedOrange
                else -> DeckOpenGreen
            }
            val bgTint = when {
                !app.isRunning -> Color.White.copy(alpha = 0.04f)
                app.isMinimized -> DeckMinimizedOrange.copy(alpha = 0.14f)
                else -> DeckOpenGreen.copy(alpha = 0.14f)
            }
            val borderWidth = if (app.isRunning) 2.dp else 1.dp
            val cornerRadius = if (compact) 14.dp else 18.dp

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier
                    .clip(RoundedCornerShape(cornerRadius))
                    .combinedClickable(
                        onClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onTap(app)
                        },
                        onLongClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                            onLongPress(app)
                        }
                    )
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
                        .padding(if (compact) 7.dp else 12.dp)
                ) {
                    if (app.iconBitmap != null) {
                        Image(
                            bitmap = app.iconBitmap,
                            contentDescription = app.name,
                            contentScale = ContentScale.Fit,
                            colorFilter = if (app.isRunning) null else greyscaleFilter,
                            modifier = Modifier
                                .fillMaxSize()
                                .alpha(if (app.isRunning) 1f else 0.50f)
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

                    // Tiny fullscreen indicator dot in top-right when app is fullscreen
                    if (app.isRunning && !app.isMinimized && app.isFullscreen) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .size(if (compact) 6.dp else 8.dp)
                                .clip(CircleShape)
                                .background(DeckOpenGreen)
                        )
                    }
                }

                Spacer(modifier = Modifier.height(if (compact) 3.dp else 5.dp))

                Text(
                    text = app.name,
                    color = Color.White.copy(alpha = if (app.isRunning) 0.92f else 0.48f),
                    fontSize = if (compact) 10.sp else 11.5.sp,
                    fontWeight = if (app.isRunning) FontWeight.SemiBold else FontWeight.Normal,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = TextAlign.Center
                )
            }
        }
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
            modifier = Modifier.padding(24.dp)
        ) {
            Icon(
                imageVector = Icons.Rounded.Apps,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.35f),
                modifier = Modifier.size(36.dp)
            )
            Text(
                text = if (isConnected) "No Mac Deck apps yet" else "Mac not connected",
                color = Color.White.copy(alpha = 0.80f),
                style = MaterialTheme.typography.titleSmall
            )
            Text(
                text = if (isConnected) {
                    "Open Jync Control Center on your Mac → Deck to pin your favorite apps."
                } else {
                    "Connect via Wireless ADB to sync your pinned Mac apps."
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
                val stateColor = if (app.isMinimized) DeckMinimizedOrange else DeckOpenGreen
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(stateColor)
                )
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                DeckDialogActionRow(
                    icon = Icons.Rounded.Fullscreen,
                    label = if (app.isFullscreen) "Exit Fullscreen" else "Toggle Fullscreen",
                    tint = DeckOpenGreen
                ) { onAction("toggleFullscreen", "Toggled fullscreen") }

                DeckDialogActionRow(
                    icon = Icons.Rounded.OpenInFull,
                    label = "Maximize / Zoom Window",
                    tint = Color(0xFF38BDF8)
                ) { onAction("maximize", "Maximized") }

                DeckDialogActionRow(
                    icon = Icons.Rounded.Remove,
                    label = if (app.isMinimized) "Restore from Dock" else "Minimize to Dock",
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
