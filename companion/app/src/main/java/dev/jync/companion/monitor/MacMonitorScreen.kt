package dev.jync.companion.monitor

import android.content.res.Configuration
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AddToQueue
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import dev.jync.companion.connection.LanDirectClient
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.trackpad.TrackpadHaptics
import dev.jync.companion.trackpad.TrackpadSender
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Interactive Mac -> Android External Monitor screen:
 * - **Extend:** Creates a real virtual macOS display ("Jync Display") matching phone aspect ratio
 * - **Mirror D1 / D2 / ...:** Mirrors any connected Mac display directly from the companion app
 * - **Interactive Touch:** Direct 1F tap (Left Click), double-tap, 1F drag, 2F tap (Right Click),
 *   and 2F scroll mapped pixel-accurately onto the streamed Mac display (with 1-tap View-Only Lock).
 */
@Composable
fun MacMonitorScreen(
    onExitFullscreenMonitor: (() -> Unit)? = null,
    onOpenDeck: (() -> Unit)? = null,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val configuration = LocalConfiguration.current
    val density = LocalDensity.current
    val haptics = remember(context) { TrackpadHaptics(context) }

    val isConnected by MuxServer.isConnected.collectAsState()
    val lanRttMs by LanDirectClient.lanRttMs.collectAsState()
    val state by MacDisplayStore.state.collectAsState()

    // Selected mode before/during stream: 0 = Extend, 1 = Mirror D1, 2 = Mirror D2, ...
    var selectedTarget by rememberSaveable { mutableIntStateOf(0) }
    var touchInteractive by rememberSaveable { mutableStateOf(true) }

    // Sync local selection when Mac reports active state
    LaunchedEffect(state.active, state.mode, state.activeDisplayIndex) {
        if (state.active) {
            selectedTarget = if (state.mode == "extend") 0 else (state.activeDisplayIndex ?: 1)
        }
    }

    val layoutDirection = LocalLayoutDirection.current
    val cutoutInsets = WindowInsets.displayCutout
    val leftCutoutDp = with(density) { cutoutInsets.getLeft(density, layoutDirection).toDp() }
    val rightCutoutDp = with(density) { cutoutInsets.getRight(density, layoutDirection).toDp() }
    val hasLeftCutout = leftCutoutDp >= 12.dp
    val hasRightCutout = !hasLeftCutout && rightCutoutDp >= 12.dp
    val safeStripWidth = when {
        hasLeftCutout -> leftCutoutDp.coerceAtLeast(44.dp)
        hasRightCutout -> rightCutoutDp.coerceAtLeast(44.dp)
        else -> 46.dp
    }

    // Compute a crisp landscape Extend resolution matching the exact full-screen video area
    // up to the camera-cutout safe area strip (zero wasted pixels!).
    val safeStripPx = with(density) { safeStripWidth.toPx() }
    val phoneMetrics = context.resources.displayMetrics
    val phoneLong = (max(phoneMetrics.widthPixels, phoneMetrics.heightPixels) - safeStripPx)
        .coerceAtLeast(1080f)
    val phoneShort = min(phoneMetrics.widthPixels, phoneMetrics.heightPixels).coerceAtLeast(720).toFloat()
    val phoneAspect = phoneLong / phoneShort
    val extendWidth = 1600
    val extendHeight = (((extendWidth / phoneAspect).roundToInt() + 8) / 16 * 16).coerceIn(640, 1088)
    val targetFps = remember(context) {
        val dm = context.getSystemService(android.hardware.display.DisplayManager::class.java)
        val hz = dm?.getDisplay(android.view.Display.DEFAULT_DISPLAY)?.refreshRate ?: 60f
        if (hz >= 110f) 120 else if (hz >= 85f) 90 else 60
    }
    val targetBitrate = if (targetFps >= 90) 12_000_000 else 8_000_000

    val physicalDisplays = state.displays.ifEmpty {
        listOf(
            MacDisplayOption(index = 1, displayId = 1, name = "Display 1", width = 1920, height = 1080),
            MacDisplayOption(index = 2, displayId = 2, name = "Display 2", width = 1920, height = 1080)
        )
    }

    fun launchTarget(target: Int) {
        selectedTarget = target
        haptics.gestureConfirm()
        if (target == 0) {
            MacDisplayStore.startExtend(
                width = extendWidth,
                height = extendHeight,
                fps = targetFps,
                bitrate = targetBitrate
            )
        } else {
            MacDisplayStore.startMirror(
                displayIndex = target,
                fps = targetFps,
                bitrate = targetBitrate
            )
        }
    }

    val isLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    if (state.active) {
        // FULL-SCREEN HARDWARE-DECODED INTERACTIVE DISPLAY + DEDICATED BEZEL CONTROL STRIP
        val videoAspect = if (state.width > 0 && state.height > 0) {
            state.width.toFloat() / state.height.toFloat()
        } else {
            16f / 9f
        }
        val tapSlopPx = with(density) { 10.dp.toPx() }
        val dragStartPx = with(density) { 8.dp.toPx() }

        val videoStage: @Composable (Modifier) -> Unit = { stageModifier ->
            Box(
                contentAlignment = Alignment.Center,
                modifier = stageModifier.background(Color.Black)
            ) {
                Box(
                    modifier = Modifier
                        .aspectRatio(videoAspect)
                        .fillMaxSize()
                ) {
                    DisposableEffect(Unit) {
                        onDispose {
                            MacDisplayDecoder.attachSurface(null)
                        }
                    }

                    AndroidView(
                        factory = { ctx ->
                            SurfaceView(ctx).apply {
                                holder.addCallback(object : SurfaceHolder.Callback {
                                    override fun surfaceCreated(holder: SurfaceHolder) {
                                        MacDisplayDecoder.attachSurface(holder.surface)
                                    }

                                    override fun surfaceChanged(
                                        holder: SurfaceHolder,
                                        format: Int,
                                        width: Int,
                                        height: Int
                                    ) {
                                        MacDisplayDecoder.attachSurface(holder.surface)
                                    }

                                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                                        MacDisplayDecoder.attachSurface(null)
                                    }
                                })
                            }
                        },
                        modifier = Modifier.fillMaxSize()
                    )

                    // Direct Touchscreen Overlay (1F click/double-click/drag, 2F right-click/scroll)
                    if (touchInteractive) {
                        Box(
                            modifier = Modifier
                                .fillMaxSize()
                                .pointerInput(Unit) {
                                    awaitPointerEventScope {
                                        var maxPointers = 0
                                        var startPos = androidx.compose.ui.geometry.Offset.Zero
                                        var lastPos = androidx.compose.ui.geometry.Offset.Zero
                                        var totalDist = 0f
                                        var isDragging = false
                                        var didScroll = false
                                        var downTime = 0L

                                        fun norm(pos: androidx.compose.ui.geometry.Offset): Pair<Float, Float> {
                                            val w = size.width.coerceAtLeast(1).toFloat()
                                            val h = size.height.coerceAtLeast(1).toFloat()
                                            return (pos.x / w).coerceIn(0f, 1f) to (pos.y / h).coerceIn(0f, 1f)
                                        }

                                        while (true) {
                                            val event = awaitPointerEvent()
                                            val active = event.changes.filter { it.pressed }
                                            if (active.isNotEmpty()) {
                                                val now = System.currentTimeMillis()
                                                if (maxPointers == 0) {
                                                    downTime = now
                                                    startPos = active[0].position
                                                    lastPos = startPos
                                                    totalDist = 0f
                                                    isDragging = false
                                                    didScroll = false
                                                }
                                                if (active.size > maxPointers) {
                                                    maxPointers = active.size
                                                    if (maxPointers > 1 && isDragging) {
                                                        val (nx, ny) = norm(lastPos)
                                                        MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_UP, nx, ny)
                                                        isDragging = false
                                                    }
                                                }

                                                when (active.size) {
                                                    1 -> {
                                                        val c = active[0]
                                                        val dx = c.position.x - c.previousPosition.x
                                                        val dy = c.position.y - c.previousPosition.y
                                                        totalDist += hypot(dx, dy)
                                                        lastPos = c.position
                                                        val (nx, ny) = norm(c.position)

                                                        if (!isDragging && totalDist >= dragStartPx) {
                                                            isDragging = true
                                                            val (sx, sy) = norm(startPos)
                                                            MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_DOWN, sx, sy)
                                                        }
                                                        if (isDragging && (abs(dx) > 0.2f || abs(dy) > 0.2f)) {
                                                            MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_MOVE, nx, ny)
                                                        }
                                                        c.consume()
                                                    }
                                                    2 -> {
                                                        val p0 = active[0]
                                                        val p1 = active[1]
                                                        val dx = ((p0.position.x - p0.previousPosition.x) +
                                                            (p1.position.x - p1.previousPosition.x)) * 0.5f
                                                        val dy = ((p0.position.y - p0.previousPosition.y) +
                                                            (p1.position.y - p1.previousPosition.y)) * 0.5f
                                                        totalDist += hypot(dx, dy)
                                                        val mid = androidx.compose.ui.geometry.Offset(
                                                            (p0.position.x + p1.position.x) * 0.5f,
                                                            (p0.position.y + p1.position.y) * 0.5f
                                                        )
                                                        lastPos = mid
                                                        if (abs(dx) > 0.4f || abs(dy) > 0.4f) {
                                                            didScroll = true
                                                            val (nx, ny) = norm(mid)
                                                            MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_MOVE, nx, ny)
                                                            TrackpadSender.sendScrollFloat(dx * 2.0f, dy * 2.0f)
                                                        }
                                                        active.forEach { it.consume() }
                                                    }
                                                    else -> active.forEach { it.consume() }
                                                }
                                            } else if (maxPointers > 0) {
                                                val elapsed = System.currentTimeMillis() - downTime
                                                val (nx, ny) = norm(lastPos)
                                                if (isDragging) {
                                                    MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_UP, nx, ny)
                                                    isDragging = false
                                                } else if (elapsed < 300L && totalDist < tapSlopPx && !didScroll) {
                                                    when (maxPointers) {
                                                        1 -> {
                                                            haptics.click()
                                                            MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_CLICK, nx, ny)
                                                        }
                                                        2 -> {
                                                            haptics.click()
                                                            MacDisplayStore.sendTouch(MacDisplayStore.TOUCH_RIGHT_CLICK, nx, ny)
                                                        }
                                                    }
                                                }
                                                maxPointers = 0
                                                totalDist = 0f
                                                didScroll = false
                                            }
                                        }
                                    }
                                }
                        )
                    }
                }

                // Bottom-left floating Deck shortcut on top of the monitor view
                if (onOpenDeck != null) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                        modifier = Modifier
                            .align(Alignment.BottomStart)
                            .padding(start = 10.dp, bottom = 10.dp)
                            .clip(CircleShape)
                            .background(Color(0xC2070B14))
                            .border(1.dp, Color(0x6638BDF8), CircleShape)
                            .clickable {
                                haptics.click()
                                onOpenDeck()
                            }
                            .padding(horizontal = 11.dp, vertical = 6.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Apps,
                            contentDescription = "Open Deck",
                            tint = Color(0xFF38BDF8),
                            modifier = Modifier.size(14.dp)
                        )
                        Text(
                            text = "Deck",
                            color = Color.White,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold
                        )
                    }
                }
            }
        }

        if (isLandscape) {
            // LANDSCAPE: 100% full-screen video up to the camera-cutout safe area, with vertical
            // controls (EXT / D1 / D2 above punch-hole; Touch/Lock + RTT + Stop below punch-hole).
            val safeAreaStrip: @Composable () -> Unit = {
                MonitorCutoutSafeAreaStrip(
                    stripWidth = safeStripWidth,
                    selectedTarget = selectedTarget,
                    physicalDisplays = physicalDisplays,
                    touchInteractive = touchInteractive,
                    lanRttMs = lanRttMs,
                    onSelectTarget = { launchTarget(it) },
                    onToggleTouch = {
                        haptics.click()
                        touchInteractive = !touchInteractive
                    },
                    onStop = {
                        haptics.dragStart()
                        MacDisplayStore.stop()
                        onExitFullscreenMonitor?.invoke()
                    }
                )
            }

            Row(
                modifier = modifier
                    .fillMaxSize()
                    .background(Color.Black)
            ) {
                if (hasLeftCutout) {
                    safeAreaStrip()
                }

                videoStage(Modifier.weight(1f).fillMaxHeight())

                if (!hasLeftCutout) {
                    safeAreaStrip()
                }
            }
        } else {
            // PORTRAIT: Display on top + sleek bottom bezel strip (zero overlap!)
            Column(
                modifier = modifier
                    .fillMaxSize()
                    .background(Color.Black)
            ) {
                videoStage(Modifier.weight(1f).fillMaxWidth())

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(Color(0xFF070910))
                        .border(1.dp, Color.White.copy(alpha = 0.12f))
                        .padding(horizontal = 10.dp, vertical = 8.dp)
                ) {
                    MonitorModeChip(
                        label = "Extend",
                        selected = selectedTarget == 0,
                        onClick = { launchTarget(0) }
                    )
                    for (disp in physicalDisplays) {
                        MonitorModeChip(
                            label = "D${disp.index}",
                            selected = selectedTarget == disp.index,
                            onClick = { launchTarget(disp.index) }
                        )
                    }

                    Spacer(modifier = Modifier.weight(1f))

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(if (touchInteractive) Color(0x3334D399) else Color(0x33FBBF24))
                            .border(
                                1.dp,
                                if (touchInteractive) Color(0xFF34D399) else Color(0xFFFBBF24),
                                CircleShape
                            )
                            .clickable {
                                haptics.click()
                                touchInteractive = !touchInteractive
                            }
                            .padding(horizontal = 9.dp, vertical = 5.dp)
                    ) {
                        Icon(
                            imageVector = if (touchInteractive) Icons.Rounded.TouchApp else Icons.Rounded.Lock,
                            contentDescription = if (touchInteractive) "Interactive Touch On" else "View-Only Locked",
                            tint = if (touchInteractive) Color(0xFF34D399) else Color(0xFFFBBF24),
                            modifier = Modifier.size(13.dp)
                        )
                        Text(
                            text = if (touchInteractive) "Touch" else "Lock",
                            color = Color.White,
                            fontSize = 10.5.sp,
                            fontWeight = FontWeight.SemiBold
                        )
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color(0xCCF43F5E))
                            .clickable {
                                haptics.dragStart()
                                MacDisplayStore.stop()
                                onExitFullscreenMonitor?.invoke()
                            }
                            .padding(horizontal = 10.dp, vertical = 5.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Stop,
                            contentDescription = "Stop Monitor",
                            tint = Color.White,
                            modifier = Modifier.size(14.dp)
                        )
                        Text(
                            text = "Stop",
                            color = Color.White,
                            fontSize = 10.5.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
            }
        }
        return
    }

    // PRE-STREAM LAUNCHER VIEW (Choose Extend / Mirror D1 / Mirror D2 right on your phone!)

    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .fillMaxSize()
            .padding(horizontal = if (isLandscape) 24.dp else 18.dp, vertical = 14.dp)
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(14.dp),
            modifier = Modifier
                .fillMaxWidth(if (isLandscape) 0.86f else 1f)
                .clip(RoundedCornerShape(26.dp))
                .background(
                    Brush.verticalGradient(
                        listOf(Color(0x331E293B), Color(0x440B1020))
                    )
                )
                .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(26.dp))
                .padding(horizontal = 20.dp, vertical = 20.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(44.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .background(
                            Brush.linearGradient(listOf(Color(0xFF38BDF8), Color(0xFF818CF8)))
                        )
                ) {
                    Icon(
                        imageVector = Icons.Rounded.DesktopWindows,
                        contentDescription = null,
                        tint = Color.White,
                        modifier = Modifier.size(24.dp)
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Monitor",
                        color = Color.White,
                        fontSize = 20.sp,
                        fontWeight = FontWeight.Bold
                    )
                    Text(
                        text = "Interactive 60fps Extend or Mirror · Tap, drag & scroll directly",
                        color = Color.White.copy(alpha = 0.65f),
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }

            if (!state.permissionGranted || !state.errorMessage.isNullOrBlank()) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(Color(0x28F59E0B))
                        .border(1.dp, Color(0x66F59E0B), RoundedCornerShape(14.dp))
                        .padding(12.dp)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.WarningAmber,
                        contentDescription = null,
                        tint = Color(0xFFFBBF24),
                        modifier = Modifier.size(20.dp)
                    )
                    Text(
                        text = state.errorMessage
                            ?: "Grant Screen Recording permission to Jync on your host computer.",
                        color = Color.White.copy(alpha = 0.90f),
                        fontSize = 12.sp
                    )
                }
            }

            // Mode Picker Cards: Extend (Virtual Jync Display) + Mirror D1 / D2 / ...
            Row(
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                DisplayOptionCard(
                    badge = "EXT",
                    title = "Extend",
                    subtitle = "Virtual ${extendWidth}×${extendHeight}",
                    icon = Icons.Rounded.AddToQueue,
                    selected = selectedTarget == 0,
                    onClick = {
                        haptics.click()
                        selectedTarget = 0
                    },
                    modifier = Modifier.weight(1f)
                )

                for (disp in physicalDisplays.take(3)) {
                    DisplayOptionCard(
                        badge = "D${disp.index}",
                        title = "Mirror D${disp.index}",
                        subtitle = disp.name,
                        icon = Icons.Rounded.DesktopWindows,
                        selected = selectedTarget == disp.index,
                        onClick = {
                            haptics.click()
                            selectedTarget = disp.index
                        },
                        modifier = Modifier.weight(1f)
                    )
                }
            }

            // Bottom Row: Interactive Touch Toggle + Start Button
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth()
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.White.copy(alpha = 0.08f))
                        .border(
                            1.dp,
                            if (touchInteractive) Color(0xFF34D399).copy(alpha = 0.6f) else Color.White.copy(alpha = 0.16f),
                            CircleShape
                        )
                        .clickable {
                            haptics.click()
                            touchInteractive = !touchInteractive
                        }
                        .padding(horizontal = 12.dp, vertical = 8.dp)
                ) {
                    Icon(
                        imageVector = if (touchInteractive) Icons.Rounded.TouchApp else Icons.Rounded.Lock,
                        contentDescription = null,
                        tint = if (touchInteractive) Color(0xFF34D399) else Color(0xFFFBBF24),
                        modifier = Modifier.size(16.dp)
                    )
                    Text(
                        text = if (touchInteractive) "Interactive Touch: On" else "View-Only Mode",
                        color = Color.White.copy(alpha = 0.90f),
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium
                    )
                }

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(
                            if (isConnected) {
                                Brush.horizontalGradient(listOf(Color(0xFF38BDF8), Color(0xFF10B981)))
                            } else {
                                Brush.horizontalGradient(listOf(Color(0x44FFFFFF), Color(0x33FFFFFF)))
                            }
                        )
                        .clickable(enabled = isConnected) {
                            launchTarget(selectedTarget)
                        }
                        .padding(horizontal = 20.dp, vertical = 10.dp)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.PlayArrow,
                        contentDescription = null,
                        tint = if (isConnected) Color(0xFF04121C) else Color.White.copy(alpha = 0.5f),
                        modifier = Modifier.size(18.dp)
                    )
                    Text(
                        text = when {
                            !isConnected -> "Connect Host"
                            selectedTarget == 0 -> "Start Extend"
                            else -> "Mirror D$selectedTarget"
                        },
                        color = if (isConnected) Color(0xFF04121C) else Color.White.copy(alpha = 0.5f),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold
                    )
                }
            }
        }
    }
}

@Composable
private fun DisplayOptionCard(
    badge: String,
    title: String,
    subtitle: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    val accent = if (badge == "EXT") Color(0xFF34D399) else Color(0xFF38BDF8)
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(5.dp),
        modifier = modifier
            .clip(RoundedCornerShape(16.dp))
            .background(if (selected) accent.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.05f))
            .border(
                width = if (selected) 1.5.dp else 1.dp,
                color = if (selected) accent else Color.White.copy(alpha = 0.12f),
                shape = RoundedCornerShape(16.dp)
            )
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 12.dp)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = if (selected) accent else Color.White.copy(alpha = 0.7f),
                modifier = Modifier.size(16.dp)
            )
            Text(
                text = badge,
                color = if (selected) accent else Color.White.copy(alpha = 0.65f),
                fontSize = 10.sp,
                fontWeight = FontWeight.ExtraBold,
                fontFamily = FontFamily.Monospace
            )
        }
        Text(
            text = title,
            color = Color.White,
            fontSize = 13.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.Center
        )
        Text(
            text = subtitle,
            color = Color.White.copy(alpha = 0.58f),
            fontSize = 10.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.Center
        )
    }
}

/**
 * Occupies the landscape camera-cutout safe area edge cleanly:
 * - Top half (above center punch-hole): Extend (`EXT`) + Mirror (`D1`, `D2`, ...)
 * - Center gap: left clear for the front camera punch-hole
 * - Bottom half (below center punch-hole): Interactive Touch/Lock toggle, RTT, and Stop
 */
@Composable
private fun MonitorCutoutSafeAreaStrip(
    stripWidth: androidx.compose.ui.unit.Dp,
    selectedTarget: Int,
    physicalDisplays: List<MacDisplayOption>,
    touchInteractive: Boolean,
    lanRttMs: Long,
    onSelectTarget: (Int) -> Unit,
    onToggleTouch: () -> Unit,
    onStop: () -> Unit
) {
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.SpaceBetween,
        modifier = Modifier
            .width(stripWidth)
            .fillMaxHeight()
            .background(Color.Black)
            .padding(vertical = 8.dp, horizontal = 3.dp)
    ) {
        // Top half (above camera punch-hole): Display mode switcher (EXT / D1 / D2)
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(5.dp),
            modifier = Modifier.fillMaxWidth()
        ) {
            MonitorBezelTile(
                label = "EXT",
                selected = selectedTarget == 0,
                accent = Color(0xFF818CF8),
                onClick = { onSelectTarget(0) }
            )
            for (disp in physicalDisplays.take(3)) {
                MonitorBezelTile(
                    label = "D${disp.index}",
                    selected = selectedTarget == disp.index,
                    accent = Color(0xFF38BDF8),
                    onClick = { onSelectTarget(disp.index) }
                )
            }
        }

        // Bottom half (below camera punch-hole): Touch/Lock toggle + RTT + Stop
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp),
            modifier = Modifier.fillMaxWidth()
        ) {
            if (lanRttMs >= 0) {
                Text(
                    text = "${lanRttMs}ms",
                    color = Color(0xFF38BDF8).copy(alpha = 0.85f),
                    fontSize = 8.5.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1,
                    softWrap = false
                )
            }

            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(if (touchInteractive) Color(0x2B34D399) else Color(0x2BFBBF24))
                    .border(
                        1.dp,
                        if (touchInteractive) Color(0xFF34D399) else Color(0xFFFBBF24),
                        RoundedCornerShape(10.dp)
                    )
                    .clickable(onClick = onToggleTouch)
                    .padding(vertical = 8.dp)
            ) {
                Icon(
                    imageVector = if (touchInteractive) Icons.Rounded.TouchApp else Icons.Rounded.Lock,
                    contentDescription = if (touchInteractive) "Interactive Touch On" else "View-Only Locked",
                    tint = if (touchInteractive) Color(0xFF34D399) else Color(0xFFFBBF24),
                    modifier = Modifier.size(16.dp)
                )
            }

            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(Color(0xCCF43F5E))
                    .clickable(onClick = onStop)
                    .padding(vertical = 8.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.Stop,
                    contentDescription = "Stop Monitor",
                    tint = Color.White,
                    modifier = Modifier.size(16.dp)
                )
            }
        }
    }
}

@Composable
private fun MonitorBezelTile(
    label: String,
    selected: Boolean,
    accent: Color,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(if (selected) accent else Color.White.copy(alpha = 0.08f))
            .border(
                width = 1.dp,
                color = if (selected) accent else Color.White.copy(alpha = 0.14f),
                shape = RoundedCornerShape(10.dp)
            )
            .clickable(onClick = onClick)
            .padding(vertical = 8.dp)
    ) {
        Text(
            text = label,
            color = if (selected) Color(0xFF04101A) else Color.White.copy(alpha = 0.90f),
            fontSize = 10.sp,
            fontWeight = FontWeight.ExtraBold,
            fontFamily = FontFamily.Monospace,
            maxLines = 1,
            softWrap = false
        )
    }
}

@Composable
private fun MonitorModeChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .clip(CircleShape)
            .background(if (selected) Color(0xFF38BDF8) else Color.White.copy(alpha = 0.10f))
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 5.dp)
    ) {
        Text(
            text = label,
            color = if (selected) Color(0xFF04121C) else Color.White.copy(alpha = 0.88f),
            fontSize = 10.5.sp,
            fontWeight = FontWeight.Bold
        )
    }
}
