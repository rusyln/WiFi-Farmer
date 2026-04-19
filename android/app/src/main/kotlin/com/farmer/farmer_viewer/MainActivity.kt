package com.farmer.farmer_viewer

import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val fgChannelName = "com.farmer.viewer/foreground_service"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, fgChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startForegroundService" -> {
                        val text = call.argument<String>("text") ?: "BLE monitor active"
                        FarmerForegroundService.start(this, text)
                        result.success(true)
                    }
                    "updateForegroundService" -> {
                        val text = call.argument<String>("text") ?: "BLE monitor active"
                        FarmerForegroundService.update(this, text)
                        result.success(true)
                    }
                    "stopForegroundService" -> {
                        FarmerForegroundService.stop(this)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
