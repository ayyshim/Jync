package dev.jync.companion.ui

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.Surface
import android.view.TextureView
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.displayCutoutPadding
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
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AccessibilityNew
import androidx.compose.material.icons.rounded.Cameraswitch
import androidx.compose.material.icons.rounded.Cast
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.FlashOff
import androidx.compose.material.icons.rounded.FlashOn
import androidx.compose.material.icons.rounded.GridView
import androidx.compose.material.icons.rounded.NotificationsActive
import androidx.compose.material.icons.rounded.StopCircle
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Videocam
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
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
import androidx.compose.ui.draw.BlurredEdgeTreatment
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.Dp
import kotlin.math.cos
import kotlin.math.sin
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import dev.jync.companion.R
import dev.jync.companion.camera.ContinuityCameraState
import dev.jync.companion.connection.HostOS
import dev.jync.companion.connection.JyncForegroundService
import dev.jync.companion.connection.KnownHostsStore
import dev.jync.companion.connection.LanDirectClient
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.deck.DeckTabScreen
import dev.jync.companion.input.JyncAccessibilityService
import dev.jync.companion.monitor.MacDisplayStore
import dev.jync.companion.monitor.MacMonitorScreen
import dev.jync.companion.notifications.JyncNotificationListenerService
import dev.jync.companion.trackpad.MacTrackpadScreen
import kotlinx.coroutines.delay

private enum class WingZoomPhase {
    LEFT,  // Disconnected (Plum/Indigo left wing)
    MID,   // Full butterfly transition midpoint
    RIGHT  // Connected (Cyan/Emerald right wing)
}

private enum class CompanionTab(
    val index: Int,
    val label: String,
    val icon: ImageVector
) {
    STATUS(0, "Status", Icons.Rounded.Devices),
    DECK(1, "Deck", Icons.Rounded.GridView),
    MONITOR(2, "Monitor", Icons.Rounded.DesktopWindows),
    CAMERA(3, "Camera", Icons.Rounded.Videocam),
    PAD(4, "Pad", Icons.Rounded.TouchApp)
}

private val JyncDarkColors = darkColorScheme(
    primary = Color(0xFF38BDF8),
    secondary = Color(0xFF10B981),
    tertiary = Color(0xFFE879F9),
    background = Color(0xFF0B0A16),
    surface = Color(0xFF131124),
    onPrimary = Color(0xFF06131D),
    onBackground = Color.White,
    onSurface = Color.White
)

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(android.graphics.Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
        )
        applyImmersiveFullScreen()
        JyncForegroundService.start(this)

        setContent {
            MaterialTheme(colorScheme = JyncDarkColors) {
                JyncCompanionApp()
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            applyImmersiveFullScreen()
        }
    }

    private fun applyImmersiveFullScreen() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        controller.systemBarsBehavior =
            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller.hide(WindowInsetsCompat.Type.systemBars())
    }
}

@Composable
private fun JyncCompanionApp() {
    var selectedTabIndex by rememberSaveable { mutableIntStateOf(CompanionTab.STATUS.index) }
    var deckFromMonitor by rememberSaveable { mutableStateOf(false) }
    val selectedTab = CompanionTab.entries.firstOrNull { it.index == selectedTabIndex } ?: CompanionTab.STATUS

    val isConnected by MuxServer.isConnected.collectAsState()
    val peerName by MuxServer.peerName.collectAsState()
    val screenConsent by JyncForegroundService.screenConsentGranted.collectAsState()
    val screenStreaming by JyncForegroundService.screenStreaming.collectAsState()
    val cameraState by JyncForegroundService.cameraState.collectAsState()
    val macDisplayState by MacDisplayStore.state.collectAsState()
    val lanUdpReady by LanDirectClient.udpReady.collectAsState()
    val lanRttMs by LanDirectClient.lanRttMs.collectAsState()

    LaunchedEffect(macDisplayState.active) {
        if (!macDisplayState.active) {
            deckFromMonitor = false
        }
    }

    val openDeckFromMonitor: () -> Unit = {
        deckFromMonitor = true
        selectedTabIndex = CompanionTab.PAD.index
    }
    val openMonitor: () -> Unit = {
        deckFromMonitor = false
        selectedTabIndex = CompanionTab.MONITOR.index
    }
    val returnToMonitor: (() -> Unit)? = if (deckFromMonitor && macDisplayState.active) {
        openMonitor
    } else {
        null
    }

    val configuration = LocalConfiguration.current
    val isLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    // Two-stage Butterfly Wing-Zoom transition driven by live tunnel state
    var wingPhase by remember { mutableStateOf(if (isConnected) WingZoomPhase.RIGHT else WingZoomPhase.LEFT) }
    var initializedConnection by remember { mutableStateOf(false) }

    LaunchedEffect(isConnected) {
        if (!initializedConnection) {
            initializedConnection = true
            wingPhase = if (isConnected) WingZoomPhase.RIGHT else WingZoomPhase.LEFT
        } else {
            val target = if (isConnected) WingZoomPhase.RIGHT else WingZoomPhase.LEFT
            if (wingPhase != target) {
                wingPhase = WingZoomPhase.MID
                delay(290L)
                wingPhase = target
            }
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
        // CleanMyMac-inspired shifting luminous ambient gradient + Wing-Zoom + Ping-Health backdrop
        LuminousCompanionBackdrop(
            tab = selectedTab,
            wingPhase = wingPhase,
            isConnected = isConnected,
            rttMs = lanRttMs
        )

        if (isLandscape) {
            if (selectedTab == CompanionTab.PAD) {
                // Landscape Trackpad: 100% edge-to-edge (no side rail, no wasted cutout padding;
                // safe-area utility strip uses the cutout edge cleanly above/below the camera hole)
                Box(modifier = Modifier.fillMaxSize()) {
                    MacTrackpadScreen(
                        startInDeckOnly = deckFromMonitor,
                        isMonitorActive = macDisplayState.active,
                        onOpenMonitor = openMonitor,
                        onReturnToMonitor = returnToMonitor
                    )
                }
            } else if (selectedTab == CompanionTab.MONITOR && macDisplayState.active) {
                // Active Monitor in landscape: 100% edge-to-edge full-screen display!
                Box(modifier = Modifier.fillMaxSize()) {
                    MacMonitorScreen(onOpenDeck = openDeckFromMonitor)
                }
            } else {
                // Other Landscape tabs keep the slim frosted left rail
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .displayCutoutPadding()
                ) {
                    FrostedLandscapeNavRail(
                        selected = selectedTab,
                        isMonitorActive = macDisplayState.active,
                        isCameraActive = cameraState.active,
                        onSelect = {
                            if (it != CompanionTab.PAD) deckFromMonitor = false
                            selectedTabIndex = it.index
                        }
                    )

                    Box(modifier = Modifier.weight(1f).fillMaxHeight()) {
                        TabStageContent(
                            selectedTab = selectedTab,
                            isConnected = isConnected,
                            peerName = peerName,
                            screenConsent = screenConsent,
                            screenStreaming = screenStreaming,
                            lanUdpReady = lanUdpReady,
                            lanRttMs = lanRttMs,
                            cameraState = cameraState,
                            isMonitorActive = macDisplayState.active,
                            startPadInDeckOnly = deckFromMonitor,
                            onOpenMonitor = openMonitor,
                            onOpenDeckFromMonitor = openDeckFromMonitor,
                            onReturnToMonitor = returnToMonitor
                        )
                    }
                }
            }
        } else {
            // Portrait: Immersive full-screen content + Frosted Bottom Bar
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .displayCutoutPadding()
            ) {
                Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    TabStageContent(
                        selectedTab = selectedTab,
                        isConnected = isConnected,
                        peerName = peerName,
                        screenConsent = screenConsent,
                        screenStreaming = screenStreaming,
                        lanUdpReady = lanUdpReady,
                        lanRttMs = lanRttMs,
                        cameraState = cameraState,
                        isMonitorActive = macDisplayState.active,
                        startPadInDeckOnly = deckFromMonitor,
                        onOpenMonitor = openMonitor,
                        onOpenDeckFromMonitor = openDeckFromMonitor,
                        onReturnToMonitor = returnToMonitor
                    )
                }

                FrostedBottomNavBar(
                    selected = selectedTab,
                    isMonitorActive = macDisplayState.active,
                    isCameraActive = cameraState.active,
                    onSelect = {
                        if (it != CompanionTab.PAD) deckFromMonitor = false
                        selectedTabIndex = it.index
                    }
                )
            }
        }
    }
}

@Composable
private fun TabStageContent(
    selectedTab: CompanionTab,
    isConnected: Boolean,
    peerName: String,
    screenConsent: Boolean,
    screenStreaming: Boolean,
    lanUdpReady: Boolean,
    lanRttMs: Long,
    cameraState: ContinuityCameraState,
    isMonitorActive: Boolean = false,
    startPadInDeckOnly: Boolean = false,
    onOpenMonitor: (() -> Unit)? = null,
    onOpenDeckFromMonitor: (() -> Unit)? = null,
    onReturnToMonitor: (() -> Unit)? = null
) {
    when (selectedTab) {
        CompanionTab.STATUS -> StatusStageView(
            isConnected = isConnected,
            peerName = peerName,
            screenConsent = screenConsent,
            screenStreaming = screenStreaming,
            lanUdpReady = lanUdpReady,
            lanRttMs = lanRttMs
        )
        CompanionTab.DECK -> DeckTabScreen(isConnected = isConnected)
        CompanionTab.MONITOR -> MacMonitorScreen(onOpenDeck = onOpenDeckFromMonitor)
        CompanionTab.CAMERA -> ContinuityCameraStudioView(cameraState = cameraState)
        CompanionTab.PAD -> MacTrackpadScreen(
            startInDeckOnly = startPadInDeckOnly,
            isMonitorActive = isMonitorActive,
            onOpenMonitor = onOpenMonitor,
            onReturnToMonitor = onReturnToMonitor
        )
    }
}

// MARK: - Shifting Luminous Ambient Backdrop + Wing-Zoom Lens

@Composable
private fun LuminousCompanionBackdrop(
    tab: CompanionTab,
    wingPhase: WingZoomPhase,
    isConnected: Boolean,
    rttMs: Long
) {
    val padTop = when {
        !isConnected -> Color(0xFF1A1429)
        rttMs in 0..25 -> Color(0xFF072E2A)   // Excellent: Emerald-Teal
        rttMs in 26..75 || rttMs < 0 -> Color(0xFF082538) // Good: Cyan-Sky
        rttMs in 76..180 -> Color(0xFF2F200A) // Fair: Amber-Gold
        else -> Color(0xFF36111B)             // High ping: Coral-Rose
    }
    val padMid = when {
        !isConnected -> Color(0xFF12101F)
        rttMs in 0..25 -> Color(0xFF0B2026)
        rttMs in 26..75 || rttMs < 0 -> Color(0xFF0B1A2A)
        rttMs in 76..180 -> Color(0xFF1D160F)
        else -> Color(0xFF210F18)
    }
    val padGlow = when {
        !isConnected -> Color(0xFF94A3B8)
        rttMs in 0..25 -> Color(0xFF10B981)
        rttMs in 26..75 || rttMs < 0 -> Color(0xFF38BDF8)
        rttMs in 76..180 -> Color(0xFFF59E0B)
        else -> Color(0xFFF43F5E)
    }

    val targetTop = when (tab) {
        CompanionTab.STATUS -> if (wingPhase == WingZoomPhase.RIGHT) Color(0xFF0A2B36) else Color(0xFF28113E)
        CompanionTab.DECK -> Color(0xFF28163A)
        CompanionTab.MONITOR -> Color(0xFF0F1B3A)
        CompanionTab.CAMERA -> Color(0xFF36132E)
        CompanionTab.PAD -> padTop
    }
    val targetMid = when (tab) {
        CompanionTab.STATUS -> if (wingPhase == WingZoomPhase.RIGHT) Color(0xFF0B1E2B) else Color(0xFF16112E)
        CompanionTab.DECK -> Color(0xFF16122B)
        CompanionTab.MONITOR -> Color(0xFF0D1429)
        CompanionTab.CAMERA -> Color(0xFF1F1129)
        CompanionTab.PAD -> padMid
    }
    val targetGlow = when (tab) {
        CompanionTab.STATUS -> if (wingPhase == WingZoomPhase.RIGHT) Color(0xFF22D3EE) else Color(0xFFC084FC)
        CompanionTab.DECK -> Color(0xFFFBBF24)
        CompanionTab.MONITOR -> Color(0xFF38BDF8)
        CompanionTab.CAMERA -> Color(0xFFFB7185)
        CompanionTab.PAD -> padGlow
    }

    val topColor by animateColorAsState(targetTop, animationSpec = tween(700), label = "bgTop")
    val midColor by animateColorAsState(targetMid, animationSpec = tween(700), label = "bgMid")
    val glowColor by animateColorAsState(targetGlow, animationSpec = tween(700), label = "bgGlow")

    val wingScale by animateFloatAsState(
        targetValue = if (wingPhase == WingZoomPhase.MID) 1.05f else 2.45f,
        animationSpec = spring(stiffness = Spring.StiffnessLow, dampingRatio = 0.85f),
        label = "wingScale"
    )
    val wingShiftFactor by animateFloatAsState(
        targetValue = when (wingPhase) {
            WingZoomPhase.MID -> 0f
            WingZoomPhase.RIGHT -> -0.22f
            WingZoomPhase.LEFT -> 0.22f
        },
        animationSpec = spring(stiffness = Spring.StiffnessLow, dampingRatio = 0.85f),
        label = "wingShift"
    )
    val wingRotation by animateFloatAsState(
        targetValue = when (wingPhase) {
            WingZoomPhase.MID -> 0f
            WingZoomPhase.RIGHT -> -6f
            WingZoomPhase.LEFT -> 6f
        },
        animationSpec = spring(stiffness = Spring.StiffnessLow, dampingRatio = 0.85f),
        label = "wingRot"
    )

    Box(modifier = Modifier.fillMaxSize()) {
        Canvas(modifier = Modifier.fillMaxSize()) {
            drawRect(
                brush = Brush.verticalGradient(
                    colors = listOf(topColor, midColor, Color(0xFF090B14))
                )
            )
            drawCircle(
                brush = Brush.radialGradient(
                    colors = listOf(glowColor.copy(alpha = 0.28f), Color.Transparent),
                    center = Offset(size.width * 0.65f, size.height * 0.22f),
                    radius = size.maxDimension * 0.58f
                ),
                radius = size.maxDimension * 0.58f,
                center = Offset(size.width * 0.65f, size.height * 0.22f)
            )
        }

        // Giant luminous translucent Butterfly wing lens on the Status tab
        if (tab == CompanionTab.STATUS) {
            Image(
                painter = painterResource(id = R.drawable.ic_jync_butterfly),
                contentDescription = null,
                modifier = Modifier
                    .align(Alignment.Center)
                    .size(340.dp)
                    .graphicsLayer {
                        scaleX = wingScale
                        scaleY = wingScale
                        translationX = size.width * wingShiftFactor
                        rotationZ = wingRotation
                        alpha = 0.20f
                    }
            )
        }
    }
}

// MARK: - Airy Frameless Status Tab

@Composable
private fun StatusStageView(
    isConnected: Boolean,
    peerName: String,
    screenConsent: Boolean,
    screenStreaming: Boolean,
    lanUdpReady: Boolean,
    lanRttMs: Long
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val peerOs by MuxServer.peerOs.collectAsState()
    val knownHosts by KnownHostsStore.hosts.collectAsState()

    LaunchedEffect(Unit) {
        KnownHostsStore.init(context)
    }

    var cameraGranted by remember { mutableStateOf(hasCameraPermission(context)) }
    var notifEnabled by remember { mutableStateOf(JyncNotificationListenerService.isEnabled()) }
    var accessibilityEnabled by remember { mutableStateOf(JyncAccessibilityService.isEnabled()) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                cameraGranted = hasCameraPermission(context)
                notifEnabled = JyncNotificationListenerService.isEnabled()
                accessibilityEnabled = JyncAccessibilityService.isEnabled()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { results ->
        cameraGranted = results[Manifest.permission.CAMERA] == true || hasCameraPermission(context)
    }

    val mediaProjectionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult()
    ) { result ->
        if (result.resultCode == Activity.RESULT_OK && result.data != null) {
            JyncForegroundService.provideMediaProjection(context, result.resultCode, result.data!!)
        }
    }

    LaunchedEffect(Unit) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            permissionLauncher.launch(arrayOf(Manifest.permission.POST_NOTIFICATIONS))
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 22.dp, vertical = 18.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Spacer(modifier = Modifier.height(10.dp))

        // Luminous Hero Butterfly Ring
        val ringColor = if (isConnected) Color(0xFF34D399) else Color(0xFFC084FC)
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .size(104.dp)
                .clip(CircleShape)
                .background(ringColor.copy(alpha = 0.12f))
                .border(1.5.dp, ringColor.copy(alpha = 0.45f), CircleShape)
        ) {
            Image(
                painter = painterResource(id = R.drawable.ic_jync_butterfly),
                contentDescription = "Jync Butterfly",
                modifier = Modifier.size(64.dp)
            )
        }

        Spacer(modifier = Modifier.height(16.dp))

        val appVersion = remember(context) {
            runCatching {
                val v = context.packageManager.getPackageInfo(context.packageName, 0).versionName
                if (v.isNullOrBlank()) "v0.1.0" else if (v.startsWith("v")) v else "v$v"
            }.getOrDefault("v0.1.0")
        }

        Text(
            text = if (isConnected) peerName else "Listening for Host",
            color = Color.White,
            fontSize = 26.sp,
            fontWeight = FontWeight.Bold,
            letterSpacing = (-0.5).sp,
            textAlign = TextAlign.Center
        )

        Spacer(modifier = Modifier.height(4.dp))

        Text(
            text = "Jync Companion · $appVersion" + if (isConnected && peerOs != HostOS.UNKNOWN) " · ${peerOs.displayLabel}" else "",
            color = if (isConnected && peerOs.isLinuxLike) Color(0xFF34D399) else Color(0xFF38BDF8).copy(alpha = 0.85f),
            fontSize = 11.5.sp,
            fontWeight = FontWeight.SemiBold,
            fontFamily = FontFamily.Monospace
        )

        Spacer(modifier = Modifier.height(8.dp))

        // Floating Status Pill (non-boxy)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(7.dp),
            modifier = Modifier
                .clip(CircleShape)
                .background(
                    if (isConnected) Color(0x2234D399) else Color.White.copy(alpha = 0.08f)
                )
                .border(
                    1.dp,
                    if (isConnected) Color(0x6634D399) else Color.White.copy(alpha = 0.14f),
                    CircleShape
                )
                .padding(horizontal = 13.dp, vertical = 6.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(7.dp)
                    .clip(CircleShape)
                    .background(if (isConnected) Color(0xFF34D399) else Color(0xFFC084FC))
            )
            Text(
                text = if (isConnected) {
                    val transport = when {
                        lanUdpReady && lanRttMs >= 0L -> "Direct LAN UDP · ${lanRttMs} ms"
                        lanUdpReady -> "Direct LAN Fast-Path"
                        else -> "ADB Tunnel"
                    }
                    if (screenStreaming) "$transport · Mirroring" else transport
                } else {
                    "Enable Wireless Debugging & pair in Jync Control Center"
                },
                color = Color.White.copy(alpha = 0.85f),
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium
            )
        }

        Spacer(modifier = Modifier.height(26.dp))

        // Airy Hairline Permissions Section (Zero Heavy Boxes!)
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                text = "CONTINUITY PERMISSIONS",
                color = Color.White.copy(alpha = 0.45f),
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                letterSpacing = 1.sp
            )
            val grantedCount = listOf(screenConsent, notifEnabled, accessibilityEnabled, cameraGranted).count { it }
            Text(
                text = "$grantedCount / 4 ready",
                color = if (grantedCount == 4) Color(0xFF34D399) else Color.White.copy(alpha = 0.55f),
                fontSize = 11.5.sp,
                fontWeight = FontWeight.SemiBold
            )
        }

        Spacer(modifier = Modifier.height(8.dp))
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))

        HairlinePermissionRow(
            icon = Icons.Rounded.Cast,
            iconTint = Color(0xFF38BDF8),
            title = "Screen Mirroring",
            subtitle = "MediaProjection H.264 stream to Desktop",
            granted = screenConsent,
            actionLabel = if (screenConsent) "Ready" else "Grant"
        ) {
            val mpm = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            mediaProjectionLauncher.launch(mpm.createScreenCaptureIntent())
        }
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))

        HairlinePermissionRow(
            icon = Icons.Rounded.NotificationsActive,
            iconTint = Color(0xFFA78BFA),
            title = "Notifications Sync",
            subtitle = "Live mirror & inline replies from Desktop",
            granted = notifEnabled,
            actionLabel = if (notifEnabled) "Enabled" else "Open"
        ) {
            context.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))

        HairlinePermissionRow(
            icon = Icons.Rounded.AccessibilityNew,
            iconTint = Color(0xFF2DD4BF),
            title = "Remote Touch & Keys",
            subtitle = "Accessibility service for remote pointer input",
            granted = accessibilityEnabled,
            actionLabel = if (accessibilityEnabled) "Enabled" else "Open"
        ) {
            context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))

        HairlinePermissionRow(
            icon = Icons.Rounded.Videocam,
            iconTint = Color(0xFFFB7185),
            title = "Continuity Camera",
            subtitle = "Phone webcam feed with live preview",
            granted = cameraGranted,
            actionLabel = if (cameraGranted) "Ready" else "Allow"
        ) {
            permissionLauncher.launch(arrayOf(Manifest.permission.CAMERA))
        }

        if (knownHosts.isNotEmpty()) {
            Spacer(modifier = Modifier.height(14.dp))
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(18.dp))
                    .background(Color.White.copy(alpha = 0.055f))
                    .border(1.dp, Color.White.copy(alpha = 0.10f), RoundedCornerShape(18.dp))
                    .padding(horizontal = 14.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = "REMEMBERED DESKTOPS",
                    color = Color.White.copy(alpha = 0.55f),
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = 1.1.sp
                )
                knownHosts.forEach { host ->
                    val isCurrent = isConnected && host.name.equals(peerName, ignoreCase = true)
                    val osTint = if (host.os.isLinuxLike) Color(0xFF34D399) else Color(0xFF38BDF8)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp))
                            .background(if (isCurrent) osTint.copy(alpha = 0.14f) else Color.White.copy(alpha = 0.04f))
                            .border(
                                1.dp,
                                if (isCurrent) osTint.copy(alpha = 0.40f) else Color.White.copy(alpha = 0.07f),
                                RoundedCornerShape(12.dp)
                            )
                            .padding(horizontal = 11.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.DesktopWindows,
                            contentDescription = null,
                            tint = osTint,
                            modifier = Modifier.size(18.dp)
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp)
                            ) {
                                Text(
                                    text = host.name,
                                    color = Color.White,
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                                Text(
                                    text = host.os.displayLabel,
                                    color = osTint,
                                    fontSize = 10.sp,
                                    fontWeight = FontWeight.Bold,
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(osTint.copy(alpha = 0.16f))
                                        .padding(horizontal = 6.dp, vertical = 1.dp)
                                )
                            }
                            if (host.lastIp.isNotBlank() || isCurrent) {
                                Text(
                                    text = buildString {
                                        if (isCurrent) append("Connected")
                                        if (host.lastIp.isNotBlank()) {
                                            if (isNotEmpty()) append(" · ")
                                            append(host.lastIp)
                                        }
                                    },
                                    color = if (isCurrent) Color(0xFF34D399) else Color.White.copy(alpha = 0.50f),
                                    fontSize = 11.sp,
                                    fontFamily = FontFamily.Monospace,
                                    maxLines = 1
                                )
                            }
                        }
                        if (!isCurrent) {
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .size(26.dp)
                                    .clip(CircleShape)
                                    .background(Color.White.copy(alpha = 0.08f))
                                    .clickable { KnownHostsStore.forget(host.id) }
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Close,
                                    contentDescription = "Forget ${host.name}",
                                    tint = Color.White.copy(alpha = 0.65f),
                                    modifier = Modifier.size(13.dp)
                                )
                            }
                        }
                    }
                }
            }
        }

        Spacer(modifier = Modifier.height(18.dp))
    }
}

@Composable
private fun HairlinePermissionRow(
    icon: ImageVector,
    iconTint: Color,
    title: String,
    subtitle: String,
    granted: Boolean,
    actionLabel: String,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(13.dp)
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .size(38.dp)
                .clip(RoundedCornerShape(11.dp))
                .background(iconTint.copy(alpha = 0.16f))
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = iconTint,
                modifier = Modifier.size(20.dp)
            )
        }

        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                color = Color.White,
                fontSize = 14.5.sp,
                fontWeight = FontWeight.SemiBold
            )
            Text(
                text = subtitle,
                color = Color.White.copy(alpha = 0.56f),
                fontSize = 12.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }

        if (granted) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color(0x1E34D399))
                    .border(1.dp, Color(0x5534D399), CircleShape)
                    .padding(horizontal = 10.dp, vertical = 5.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.CheckCircle,
                    contentDescription = null,
                    tint = Color(0xFF34D399),
                    modifier = Modifier.size(14.dp)
                )
                Text(
                    text = actionLabel,
                    color = Color(0xFF34D399),
                    fontSize = 11.5.sp,
                    fontWeight = FontWeight.SemiBold
                )
            }
        } else {
            Box(
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color.White)
                    .padding(horizontal = 13.dp, vertical = 6.dp)
            ) {
                Text(
                    text = actionLabel,
                    color = Color(0xFF0E0B1A),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Bold
                )
            }
        }
    }
}

// MARK: - Continuity Camera Studio with Live What's-Being-Captured Viewfinder

@Composable
private fun ContinuityCameraStudioView(cameraState: ContinuityCameraState) {
    val context = LocalContext.current
    var cameraGranted by remember { mutableStateOf(hasCameraPermission(context)) }
    val cameraPermLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        cameraGranted = granted
        if (granted) {
            JyncForegroundService.instance?.startContinuityCameraLocal(cameraState.lens)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Minimal Header
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column {
                Text(
                    text = "Continuity Camera",
                    color = Color.White,
                    fontSize = 23.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = (-0.4).sp
                )
                Text(
                    text = if (cameraState.active) {
                        "Live viewfinder · Streaming to Desktop (${cameraState.width}×${cameraState.height} @ ${cameraState.fps}fps)"
                    } else {
                        "Hardware H.264 feed with live on-device preview"
                    },
                    color = Color.White.copy(alpha = 0.62f),
                    fontSize = 12.sp
                )
            }
        }

        // Full-Bleed Rounded Live Camera2 Viewfinder
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(26.dp))
                .background(Color(0xFF0A0812))
                .border(
                    1.dp,
                    if (cameraState.active) Color(0x66FB7185) else Color.White.copy(alpha = 0.14f),
                    RoundedCornerShape(26.dp)
                )
        ) {
            CameraPreviewTexture(
                streamWidth = cameraState.width,
                streamHeight = cameraState.height,
                rotationDegrees = cameraState.rotationDegrees,
                isFrontLens = cameraState.lens == "front",
                modifier = Modifier.fillMaxSize()
            )

            // Standby Overlay when not streaming
            if (!cameraState.active) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color(0xBB0B0816))
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                        modifier = Modifier.padding(24.dp)
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(62.dp)
                                .clip(CircleShape)
                                .background(Color(0x28FB7185))
                                .border(1.dp, Color(0x55FB7185), CircleShape)
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Videocam,
                                contentDescription = null,
                                tint = Color(0xFFFB7185),
                                modifier = Modifier.size(30.dp)
                            )
                        }
                        Text(
                            text = "Camera Standby",
                            color = Color.White,
                            fontSize = 17.sp,
                            fontWeight = FontWeight.SemiBold
                        )
                        Text(
                            text = "Start from here or Control Center to stream live video to your desktop.",
                            color = Color.White.copy(alpha = 0.58f),
                            fontSize = 12.5.sp,
                            textAlign = TextAlign.Center
                        )
                    }
                }
            }

            // Floating Live Telemetry Pill at Top of Viewfinder
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(14.dp)
                    .clip(CircleShape)
                    .background(Color(0x990C0A16))
                    .border(1.dp, Color.White.copy(alpha = 0.16f), CircleShape)
                    .padding(horizontal = 11.dp, vertical = 5.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(if (cameraState.active) Color(0xFFFB7185) else Color.White.copy(alpha = 0.4f))
                )
                Text(
                    text = if (cameraState.active) {
                        "LIVE · ${cameraState.lens.uppercase()} · ${cameraState.fps} FPS"
                    } else {
                        "STANDBY · ${cameraState.lens.uppercase()}"
                    },
                    color = Color.White,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = 0.4.sp
                )
            }
        }

        // Sleek Floating Control Dock (Flip · Start/Stop · Torch)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically
        ) {
            // Flip Lens
            GlassCircleControl(
                icon = Icons.Rounded.Cameraswitch,
                contentDescription = "Flip Lens",
                active = false,
                enabled = true
            ) {
                JyncForegroundService.instance?.flipContinuityLens()
            }

            // Primary Start / Stop Pill
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier
                    .height(52.dp)
                    .clip(CircleShape)
                    .background(
                        if (cameraState.active) Color(0xFFE11D48) else Color.White
                    )
                    .clickable {
                        val svc = JyncForegroundService.instance ?: return@clickable
                        if (cameraState.active) {
                            svc.stopContinuityCameraLocal()
                        } else if (!cameraGranted) {
                            cameraPermLauncher.launch(Manifest.permission.CAMERA)
                        } else {
                            svc.startContinuityCameraLocal(cameraState.lens)
                        }
                    }
                    .padding(horizontal = 26.dp)
            ) {
                Icon(
                    imageVector = if (cameraState.active) Icons.Rounded.StopCircle else Icons.Rounded.Videocam,
                    contentDescription = null,
                    tint = if (cameraState.active) Color.White else Color(0xFF0D0A18),
                    modifier = Modifier.size(20.dp)
                )
                Text(
                    text = if (cameraState.active) "Stop Camera" else "Start Camera",
                    color = if (cameraState.active) Color.White else Color(0xFF0D0A18),
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.Bold
                )
            }

            // Torch Toggle
            GlassCircleControl(
                icon = if (cameraState.torch) Icons.Rounded.FlashOn else Icons.Rounded.FlashOff,
                contentDescription = "Flashlight",
                active = cameraState.torch,
                enabled = cameraState.lens == "rear"
            ) {
                JyncForegroundService.instance?.toggleContinuityTorch()
            }
        }
    }
}

@Composable
private fun GlassCircleControl(
    icon: ImageVector,
    contentDescription: String,
    active: Boolean,
    enabled: Boolean,
    onClick: () -> Unit
) {
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(52.dp)
            .alpha(if (enabled) 1f else 0.35f)
            .clip(CircleShape)
            .background(if (active) Color(0x33FBBF24) else Color.White.copy(alpha = 0.10f))
            .border(
                1.dp,
                if (active) Color(0xFFFBBF24) else Color.White.copy(alpha = 0.18f),
                CircleShape
            )
            .clickable(enabled = enabled, onClick = onClick)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = if (active) Color(0xFFFBBF24) else Color.White,
            modifier = Modifier.size(22.dp)
        )
    }
}

/**
 * Hardware-accelerated `TextureView` hosting the live Camera2 viewfinder Surface so it
 * clips cleanly to Compose rounded corners and preserves aspect ratio without stretching.
 */
@Composable
private fun CameraPreviewTexture(
    streamWidth: Int,
    streamHeight: Int,
    rotationDegrees: Int,
    isFrontLens: Boolean,
    modifier: Modifier = Modifier
) {
    var activeSurface by remember { mutableStateOf<Surface?>(null) }

    DisposableEffect(Unit) {
        onDispose {
            JyncForegroundService.instance?.attachCameraPreviewSurface(null)
            activeSurface?.release()
            activeSurface = null
        }
    }

    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            TextureView(ctx).apply {
                surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                    override fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int) {
                        st.setDefaultBufferSize(streamWidth, streamHeight)
                        applyCenterCropTransform(this@apply, width, height, streamWidth, streamHeight, rotationDegrees, isFrontLens)
                        val surface = Surface(st)
                        activeSurface?.release()
                        activeSurface = surface
                        JyncForegroundService.instance?.attachCameraPreviewSurface(surface)
                    }

                    override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int) {
                        applyCenterCropTransform(this@apply, width, height, streamWidth, streamHeight, rotationDegrees, isFrontLens)
                    }

                    override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                        JyncForegroundService.instance?.attachCameraPreviewSurface(null)
                        activeSurface?.release()
                        activeSurface = null
                        return true
                    }

                    override fun onSurfaceTextureUpdated(st: SurfaceTexture) = Unit
                }
            }
        },
        update = { tv ->
            if (tv.width > 0 && tv.height > 0) {
                applyCenterCropTransform(tv, tv.width, tv.height, streamWidth, streamHeight, rotationDegrees, isFrontLens)
            }
        }
    )
}

private fun applyCenterCropTransform(
    textureView: TextureView,
    viewWidth: Int,
    viewHeight: Int,
    bufferWidth: Int,
    bufferHeight: Int,
    rotationDegrees: Int,
    isFrontLens: Boolean
) {
    if (viewWidth <= 0 || viewHeight <= 0 || bufferWidth <= 0 || bufferHeight <= 0) return

    val matrix = Matrix()
    val cx = viewWidth / 2f
    val cy = viewHeight / 2f

    // Camera2 TextureView automatically aligns buffer to display rotation when portrait;
    // compute proportional center-crop scale so preview never stretches.
    val isPortraitView = viewHeight > viewWidth
    val effectiveBufW = if (isPortraitView && (rotationDegrees == 90 || rotationDegrees == 270)) {
        bufferHeight.toFloat()
    } else {
        bufferWidth.toFloat()
    }
    val effectiveBufH = if (isPortraitView && (rotationDegrees == 90 || rotationDegrees == 270)) {
        bufferWidth.toFloat()
    } else {
        bufferHeight.toFloat()
    }

    val viewRatio = viewWidth.toFloat() / viewHeight.toFloat()
    val bufRatio = effectiveBufW / effectiveBufH

    val scaleX: Float
    val scaleY: Float
    if (bufRatio > viewRatio) {
        scaleX = bufRatio / viewRatio
        scaleY = 1f
    } else {
        scaleX = 1f
        scaleY = viewRatio / bufRatio
    }

    matrix.setScale(if (isFrontLens) -scaleX else scaleX, scaleY, cx, cy)
    textureView.setTransform(matrix)
}

// MARK: - Frosted Navigation Bars (Portrait Bottom Bar & Landscape Slim Rail)

@Composable
private fun FrostedBottomNavBar(
    selected: CompanionTab,
    isMonitorActive: Boolean,
    isCameraActive: Boolean,
    onSelect: (CompanionTab) -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(Color(0xCC0D0B18))
    ) {
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 10.dp, vertical = 8.dp),
            horizontalArrangement = Arrangement.SpaceEvenly,
            verticalAlignment = Alignment.CenterVertically
        ) {
            CompanionTab.entries.forEach { tab ->
                val isSelected = tab == selected
                val showActiveGlow = !isSelected && (
                    (tab == CompanionTab.MONITOR && isMonitorActive) ||
                        (tab == CompanionTab.CAMERA && isCameraActive)
                    )
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(3.dp),
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(14.dp))
                        .background(if (isSelected) Color.White.copy(alpha = 0.12f) else Color.Transparent)
                        .clickable { onSelect(tab) }
                        .padding(vertical = 7.dp)
                ) {
                    NavTabIcon(
                        tab = tab,
                        isSelected = isSelected,
                        showGradientGlow = showActiveGlow,
                        size = 20.dp
                    )
                    Text(
                        text = tab.label,
                        color = when {
                            isSelected -> Color.White
                            showActiveGlow -> Color(0xFFBAE6FD)
                            else -> Color.White.copy(alpha = 0.50f)
                        },
                        fontSize = 11.sp,
                        fontWeight = if (isSelected || showActiveGlow) FontWeight.SemiBold else FontWeight.Medium
                    )
                }
            }
        }
    }
}

@Composable
private fun FrostedLandscapeNavRail(
    selected: CompanionTab,
    isMonitorActive: Boolean,
    isCameraActive: Boolean,
    onSelect: (CompanionTab) -> Unit
) {
    Row(modifier = Modifier.fillMaxHeight()) {
        Column(
            modifier = Modifier
                .width(64.dp)
                .fillMaxHeight()
                .background(Color(0xCC0D0B18))
                .padding(vertical = 10.dp, horizontal = 6.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            CompanionTab.entries.forEach { tab ->
                val isSelected = tab == selected
                val showActiveGlow = !isSelected && (
                    (tab == CompanionTab.MONITOR && isMonitorActive) ||
                        (tab == CompanionTab.CAMERA && isCameraActive)
                    )
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(if (isSelected) Color.White.copy(alpha = 0.14f) else Color.Transparent)
                        .clickable { onSelect(tab) }
                        .padding(vertical = 8.dp)
                ) {
                    NavTabIcon(
                        tab = tab,
                        isSelected = isSelected,
                        showGradientGlow = showActiveGlow,
                        size = 19.dp
                    )
                    Text(
                        text = tab.label,
                        color = when {
                            isSelected -> Color.White
                            showActiveGlow -> Color(0xFFBAE6FD)
                            else -> Color.White.copy(alpha = 0.50f)
                        },
                        fontSize = 9.5.sp,
                        fontWeight = if (isSelected || showActiveGlow) FontWeight.SemiBold else FontWeight.Medium
                    )
                }
            }
        }
        Box(
            modifier = Modifier
                .width(1.dp)
                .fillMaxHeight()
                .background(Color.White.copy(alpha = 0.08f))
        )
    }
}

@Composable
private fun NavTabIcon(
    tab: CompanionTab,
    isSelected: Boolean,
    showGradientGlow: Boolean,
    size: Dp
) {
    if (!showGradientGlow) {
        Icon(
            imageVector = tab.icon,
            contentDescription = tab.label,
            tint = if (isSelected) Color.White else Color.White.copy(alpha = 0.50f),
            modifier = Modifier.size(size)
        )
        return
    }

    val transition = rememberInfiniteTransition(label = "monitorIconGlow")
    val angleDeg by transition.animateFloat(
        initialValue = 0f,
        targetValue = 360f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 2600, easing = LinearEasing),
            repeatMode = RepeatMode.Restart
        ),
        label = "glowAngle"
    )
    val pulse by transition.animateFloat(
        initialValue = 0.68f,
        targetValue = 1.0f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 1300, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Reverse
        ),
        label = "glowPulse"
    )

    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(size)
            .drawBehind {
                val rad = Math.toRadians(angleDeg.toDouble())
                val orbit = this.size.maxDimension * 0.22f
                val ox = (cos(rad) * orbit).toFloat()
                val oy = (sin(rad) * orbit).toFloat()
                val haloRadius = this.size.maxDimension * 0.92f
                drawCircle(
                    brush = Brush.radialGradient(
                        colors = listOf(
                            Color(0xFF38BDF8).copy(alpha = 0.42f * pulse),
                            Color.Transparent
                        ),
                        center = Offset(center.x - ox, center.y - oy),
                        radius = haloRadius
                    ),
                    radius = haloRadius,
                    center = Offset(center.x - ox, center.y - oy)
                )
                drawCircle(
                    brush = Brush.radialGradient(
                        colors = listOf(
                            Color(0xFFE879F9).copy(alpha = 0.36f * pulse),
                            Color.Transparent
                        ),
                        center = Offset(center.x + ox, center.y + oy),
                        radius = haloRadius
                    ),
                    radius = haloRadius,
                    center = Offset(center.x + ox, center.y + oy)
                )
            }
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Icon(
                imageVector = tab.icon,
                contentDescription = null,
                tint = Color.White,
                modifier = Modifier
                    .size(size)
                    .alpha(0.85f * pulse)
                    .blur(radius = 3.5.dp, edgeTreatment = BlurredEdgeTreatment.Unbounded)
                    .graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)
                    .drawWithContent {
                        drawContent()
                        drawRect(
                            brush = monitorOutlineGradient(angleDeg, this.size),
                            blendMode = BlendMode.SrcIn
                        )
                    }
            )
        }
        Icon(
            imageVector = tab.icon,
            contentDescription = tab.label,
            tint = Color.White,
            modifier = Modifier
                .size(size)
                .graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)
                .drawWithContent {
                    drawContent()
                    drawRect(
                        brush = monitorOutlineGradient(angleDeg, this.size),
                        blendMode = BlendMode.SrcIn
                    )
                }
        )
    }
}

private fun monitorOutlineGradient(angleDeg: Float, size: Size): Brush {
    val rad = Math.toRadians(angleDeg.toDouble())
    val cx = size.width / 2f
    val cy = size.height / 2f
    val halfDiag = size.maxDimension * 0.72f
    val dx = (cos(rad) * halfDiag).toFloat()
    val dy = (sin(rad) * halfDiag).toFloat()
    return Brush.linearGradient(
        colors = listOf(
            Color(0xFF38BDF8),
            Color(0xFF818CF8),
            Color(0xFFE879F9),
            Color(0xFF34D399)
        ),
        start = Offset(cx - dx, cy - dy),
        end = Offset(cx + dx, cy + dy)
    )
}

private fun hasCameraPermission(context: Context): Boolean {
    return ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
        PackageManager.PERMISSION_GRANTED
}
