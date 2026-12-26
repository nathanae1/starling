package org.starlingsocial.starling

import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity (not FlutterActivity): local_auth requires a
// FragmentActivity host for its biometric prompt.
class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(QrScannerPlugin())
        flutterEngine.plugins.add(MdnsPlugin())
        flutterEngine.plugins.add(WifiAwarePlugin())

        // FLAG_SECURE toggle for the recovery-phrase screens: blocks
        // screenshots and hides the app in the recents switcher while set.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "starling/secure_screen",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "enable" -> {
                    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    result.success(null)
                }
                "disable" -> {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}
