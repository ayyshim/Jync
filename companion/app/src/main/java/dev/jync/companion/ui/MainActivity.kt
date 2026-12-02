package dev.jync.companion.ui

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import dev.jync.companion.camera.ContinuityCameraState
import dev.jync.companion.connection.JyncForegroundService
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.input.JyncAccessibilityService
import dev.jync.companion.notifications.JyncNotificationListenerService
import dev.jync.companion.trackpad.MacTrackpadScreen

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        JyncForegroundService.start(this)

        setContent {
            MaterialTheme {
                JyncCompanionApp()
            }
        }
    }
}

@Composable
private fun JyncCompanionApp() {
    var selectedTab by remember { mutableIntStateOf(0) }
    val isConnected by MuxServer.isConnected.collectAsState()
    val peerName by MuxServer.peerName.collectAsState()
    val screenConsent by JyncForegroundService.screenConsentGranted.collectAsState()
    val screenStreaming by JyncForegroundService.screenStreaming.collectAsState()
    val cameraState by JyncForegroundService.cameraState.collectAsState()

    Scaffold(
        bottomBar = {
            NavigationBar {
                NavigationBarItem(
                    selected = selectedTab == 0,
                    onClick = { selectedTab = 0 },
                    icon = { Text("●") },
                    label = { Text("Status") }
                )
                NavigationBarItem(
                    selected = selectedTab == 1,
                    onClick = { selectedTab = 1 },
                    icon = { Text("◉") },
                    label = { Text("Camera") }
                )
                NavigationBarItem(
                    selected = selectedTab == 2,
                    onClick = { selectedTab = 2 },
                    icon = { Text("▭") },
                    label = { Text("Trackpad") }
                )
            }
        }
    ) { padding ->
        when (selectedTab) {
            0 -> StatusAndPermissionsTab(
                isConnected = isConnected,
                peerName = peerName,
                screenConsent = screenConsent,
                screenStreaming = screenStreaming,
                modifier = Modifier.padding(padding)
            )
            1 -> ContinuityCameraTab(
                cameraState = cameraState,
                modifier = Modifier.padding(padding)
            )
            2 -> MacTrackpadScreen(modifier = Modifier.padding(padding))
        }
    }
}

@Composable
private fun StatusAndPermissionsTab(
    isConnected: Boolean,
    peerName: String,
    screenConsent: Boolean,
    screenStreaming: Boolean,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    var cameraGranted by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                PackageManager.PERMISSION_GRANTED
        )
    }

    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { results ->
        cameraGranted = results[Manifest.permission.CAMERA] == true || cameraGranted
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
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text("Jync Companion", style = MaterialTheme.typography.headlineSmall)
        Text(
            "Unrooted macOS ↔ Android Continuity Suite over Wireless ADB",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )

        // Connection Status Card
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = if (isConnected) "Connected to $peerName" else "Listening for Mac",
                    style = MaterialTheme.typography.titleMedium
                )
                Text(
                    text = if (isConnected) {
                        "Multiplexed loopback tunnel active • Screen stream: ${if (screenStreaming) "Active" else "Standby"}"
                    } else {
                        "Enable Wireless Debugging in Developer Options and connect from Jync on macOS."
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }

        // Permissions Checklist
        Text("Permissions (Unrooted Android 11+)", style = MaterialTheme.typography.titleMedium)

        PermissionRow(
            title = "Screen Capture (MediaProjection)",
            subtitle = "Streams apps & display to macOS Metal windows",
            granted = screenConsent,
            actionLabel = if (screenConsent) "Ready" else "Grant"
        ) {
            val mpm = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            mediaProjectionLauncher.launch(mpm.createScreenCaptureIntent())
        }

        PermissionRow(
            title = "Notification Listener",
            subtitle = "Two-way notification sync & inline replies",
            granted = JyncNotificationListenerService.isEnabled(),
            actionLabel = "Settings"
        ) {
            context.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }

        PermissionRow(
            title = "Accessibility Service",
            subtitle = "Receives Mac mouse, scroll & keyboard events",
            granted = JyncAccessibilityService.isEnabled(),
            actionLabel = "Settings"
        ) {
            context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }

        PermissionRow(
            title = "Camera (Continuity Webcam)",
            subtitle = "Streams phone camera to macOS CMIOExtension",
            granted = cameraGranted,
            actionLabel = if (cameraGranted) "Granted" else "Allow"
        ) {
            permissionLauncher.launch(arrayOf(Manifest.permission.CAMERA))
        }
    }
}

@Composable
private fun PermissionRow(
    title: String,
    subtitle: String,
    granted: Boolean,
    actionLabel: String,
    onClick: () -> Unit
) {
    Card(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Column(modifier = Modifier.weight(1f).padding(end = 12.dp)) {
                Text(title, style = MaterialTheme.typography.titleSmall)
                Text(
                    subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            if (granted) {
                OutlinedButton(onClick = onClick) { Text("✓ $actionLabel") }
            } else {
                Button(onClick = onClick) { Text(actionLabel) }
            }
        }
    }
}

@Composable
private fun ContinuityCameraTab(
    cameraState: ContinuityCameraState,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text("Continuity Camera", style = MaterialTheme.typography.headlineSmall)
        Text(
            "Streams CameraX H.264 frames directly into your Mac's virtual CMIOExtension webcam (Zoom, Meet, FaceTime, OBS).",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )

        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = if (cameraState.active) "Streaming (${cameraState.lens.uppercase()})" else "Standby",
                    style = MaterialTheme.typography.titleMedium
                )
                Text(
                    text = "${cameraState.width}×${cameraState.height} @ ${cameraState.fps} fps • Torch: ${if (cameraState.torch) "ON" else "OFF"}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Button(
                onClick = {
                    val svc = JyncForegroundService.instance ?: return@Button
                    if (cameraState.active) svc.stopContinuityCameraLocal()
                    else svc.startContinuityCameraLocal(cameraState.lens)
                },
                modifier = Modifier.weight(1f)
            ) {
                Text(if (cameraState.active) "Stop Camera" else "Start Camera")
            }

            FilledTonalButton(
                onClick = { JyncForegroundService.instance?.flipContinuityLens() },
                modifier = Modifier.weight(1f)
            ) {
                Text("Flip Lens")
            }
        }

        OutlinedButton(
            onClick = { JyncForegroundService.instance?.toggleContinuityTorch() },
            enabled = cameraState.lens == "rear",
            modifier = Modifier.fillMaxWidth()
        ) {
            Text(if (cameraState.torch) "Turn Flashlight Off" else "Turn Flashlight On")
        }

        Spacer(modifier = Modifier.height(8.dp))
    }
}
