package com.macconnect.companion.ui

import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@Composable
fun QrPairingCard(
    cameraGranted: Boolean,
    isPairingBusy: Boolean,
    onRequestCameraPermission: () -> Unit,
    onQrPayloadDetected: (String) -> Unit,
    onCancel: () -> Unit,
) {
    var manualJson by remember { mutableStateOf("") }
    var useCamera by remember { mutableStateOf(cameraGranted) }

    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Pair with Mac (TLS 1.3 QR Challenge)", style = MaterialTheme.typography.titleMedium)

            if (useCamera && cameraGranted) {
                CameraQrPreview(
                    onCodeScanned = { text ->
                        useCamera = false
                        onQrPayloadDetected(text)
                    },
                )
            } else if (!cameraGranted) {
                Text(
                    "Camera access is used strictly to scan the MacConnect pairing QR code.",
                    style = MaterialTheme.typography.bodySmall,
                )
                Button(onClick = onRequestCameraPermission) {
                    Text("Allow Camera for QR Scan")
                }
            } else {
                Button(onClick = { useCamera = true }) {
                    Text("Open Camera QR Scanner")
                }
            }

            OutlinedTextField(
                value = manualJson,
                onValueChange = { manualJson = it },
                label = { Text("Manual QR JSON Fallback") },
                singleLine = false,
                maxLines = 4,
                modifier = Modifier.fillMaxWidth(),
            )

            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = { onQrPayloadDetected(manualJson) },
                    enabled = !isPairingBusy && manualJson.isNotBlank(),
                ) {
                    Text(if (isPairingBusy) "Pairing…" else "Pair with Payload")
                }
                OutlinedButton(onClick = onCancel, enabled = !isPairingBusy) {
                    Text("Cancel")
                }
            }
        }
    }
}

@Composable
private fun CameraQrPreview(
    onCodeScanned: (String) -> Unit,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val executor = remember { Executors.newSingleThreadExecutor() }
    val handled = remember { AtomicBoolean(false) }

    DisposableEffect(Unit) {
        onDispose {
            executor.shutdown()
        }
    }

    AndroidView(
        modifier = Modifier
            .fillMaxWidth()
            .height(240.dp),
        factory = { ctx ->
            val previewView = PreviewView(ctx)
            val cameraProviderFuture = ProcessCameraProvider.getInstance(ctx)
            cameraProviderFuture.addListener(
                {
                    val cameraProvider = cameraProviderFuture.get()
                    val preview = Preview.Builder().build().apply {
                        surfaceProvider = previewView.surfaceProvider
                    }
                    val analysis = ImageAnalysis.Builder()
                        .setTargetResolution(Size(1280, 720))
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()

                    val reader = MultiFormatReader().apply {
                        setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)))
                    }

                    analysis.setAnalyzer(executor) { imageProxy ->
                        decodeQrFrame(imageProxy, reader) { decoded ->
                            if (handled.compareAndSet(false, true)) {
                                ContextCompat.getMainExecutor(ctx).execute {
                                    onCodeScanned(decoded)
                                }
                            }
                        }
                    }

                    runCatching {
                        cameraProvider.unbindAll()
                        cameraProvider.bindToLifecycle(
                            lifecycleOwner,
                            CameraSelector.DEFAULT_BACK_CAMERA,
                            preview,
                            analysis,
                        )
                    }
                },
                ContextCompat.getMainExecutor(ctx),
            )
            previewView
        },
    )
}

private fun decodeQrFrame(
    image: ImageProxy,
    reader: MultiFormatReader,
    onResult: (String) -> Unit,
) {
    try {
        val plane = image.planes.firstOrNull() ?: return
        val buffer = plane.buffer
        val bytes = ByteArray(buffer.remaining())
        buffer.get(bytes)

        val source = PlanarYUVLuminanceSource(
            bytes,
            plane.rowStride,
            image.height,
            0,
            0,
            image.width,
            image.height,
            false,
        )
        val bitmap = BinaryBitmap(HybridBinarizer(source))
        val result = reader.decodeWithState(bitmap)
        if (!result.text.isNullOrBlank()) {
            onResult(result.text)
        }
    } catch (_: Throwable) {
        // Frame did not contain a readable QR code
    } finally {
        reader.reset()
        image.close()
    }
}
