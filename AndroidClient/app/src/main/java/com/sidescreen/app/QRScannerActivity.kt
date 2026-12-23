package com.sidescreen.app

import android.content.Intent
import android.os.Bundle
import android.util.Log
import android.widget.Button
import android.widget.Toast
import androidx.annotation.OptIn
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.CameraSelector
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@OptIn(markerClass = [ExperimentalGetImage::class])
class QRScannerActivity : AppCompatActivity() {
    private val scannerDelegate =
        lazy {
            BarcodeScanning.getClient(
                BarcodeScannerOptions.Builder()
                    .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
                    .build(),
            )
        }
    private val scanner by scannerDelegate
    private val uiExecutor by lazy { ContextCompat.getMainExecutor(this) }
    private val scannerLock = Any()
    @Volatile private var destroyed = false
    private val analyzerExecutor =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "SideScreenQrAnalyzer").apply { isDaemon = true }
        }
    private val alreadyDelivered = AtomicBoolean(false)
    private var cameraProvider: ProcessCameraProvider? = null

    // Touched only from main-executor callbacks, so it needs no synchronization.
    private var lastRejectedQr: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_qr_scanner)
        findViewById<Button>(R.id.cancelButton).setOnClickListener { finishCanceled() }
        startCamera()
    }

    private fun startCamera() {
        val previewView = findViewById<PreviewView>(R.id.preview)
        val providerFuture = ProcessCameraProvider.getInstance(this)
        providerFuture.addListener({
            if (isFinishing || isDestroyed) return@addListener
            try {
                val provider = providerFuture.get()
                cameraProvider = provider
                val preview =
                    Preview.Builder().build().also {
                        it.setSurfaceProvider(previewView.surfaceProvider)
                    }
                val analyzer =
                    ImageAnalysis.Builder()
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()
                // Camera/ML analysis is not UI work. Keep it off the main thread so
                // pairing cannot compete with lifecycle and rendering callbacks.
                analyzer.setAnalyzer(analyzerExecutor, this::analyze)
                val selector =
                    when {
                        provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA) -> CameraSelector.DEFAULT_BACK_CAMERA
                        provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA) -> CameraSelector.DEFAULT_FRONT_CAMERA
                        else -> throw IllegalStateException("No camera available")
                    }
                provider.unbindAll()
                provider.bindToLifecycle(this, selector, preview, analyzer)
            } catch (e: Exception) {
                Log.e(TAG, "Camera bind failed", e)
                Toast.makeText(this, "QR scanning unavailable on this device — use USB mode", Toast.LENGTH_LONG).show()
                finishCanceled()
            }
        }, uiExecutor)
    }

    private fun analyze(proxy: ImageProxy) {
        val mediaImage = proxy.image
        if (mediaImage == null || destroyed || alreadyDelivered.get()) {
            proxy.close()
            return
        }

        val scanner =
            synchronized(scannerLock) {
                if (destroyed) {
                    proxy.close()
                    return
                }
                scannerDelegate.value
            }
        val scanTask =
            try {
                scanner.process(InputImage.fromMediaImage(mediaImage, proxy.imageInfo.rotationDegrees))
            } catch (e: Exception) {
                Log.e(TAG, "Could not start ML Kit scan", e)
                proxy.close()
                return
            }
        scanTask
            .addOnSuccessListener(mainExecutor) { barcodes ->
                if (isFinishing || isDestroyed) return@addOnSuccessListener
                val raw = barcodes.firstOrNull { it.rawValue?.startsWith("sidescreen://") == true }?.rawValue
                if (raw != null && alreadyDelivered.compareAndSet(false, true)) {
                    val parsed = PairingURL.parse(raw)
                    if (parsed == null) {
                        if (lastRejectedQr != raw) {
                            lastRejectedQr = raw
                            Toast.makeText(this, "Invalid QR, expected SideTab pairing code", Toast.LENGTH_SHORT).show()
                        }
                        alreadyDelivered.set(false)
                    } else {
                        setResult(RESULT_OK, Intent().putExtra(EXTRA_URL, raw))
                        finish()
                    }
                }
            }
            .addOnFailureListener(mainExecutor) { e ->
                if (!isDestroyed) {
                    Log.e(TAG, "ML Kit scan error", e)
                }
            }
            .addOnCompleteListener { proxy.close() }
    }

    override fun onDestroy() {
        runCatching { cameraProvider?.unbindAll() }
        cameraProvider = null
        analyzerExecutor.shutdownNow()
        synchronized(scannerLock) {
            destroyed = true
            if (scannerDelegate.isInitialized()) {
                runCatching { scanner.close() }
                    .onFailure { Log.w(TAG, "ML Kit scanner close failed", it) }
            }
        }
        super.onDestroy()
    }

    private fun finishCanceled() {
        setResult(RESULT_CANCELED)
        finish()
    }

    companion object {
        private const val TAG = "QRScanner"
        const val EXTRA_URL = "qr_url"
    }
}
