package com.mydesk.mydesk

import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// Dart 平台通道 `mydesk/input` 的 Android 端（与 Windows SendInput 插件
/// 同名同协议，见 lib/services/input_injector.dart）：
/// - `inject`：参数是事件 Map，交给 MydeskAccessibilityService 执行；
///   服务未启用时回 error(accessibility_disabled)，Dart 端可据此提示用户。
/// - `isAccessibilityEnabled`：查本服务是否在系统已启用无障碍列表里。
/// - `openAccessibilitySettings`：打开系统无障碍设置页。
object InputChannelHandler {

    private const val CHANNEL_NAME = "mydesk/input"

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            when (call.method) {
                "inject" -> {
                    @Suppress("UNCHECKED_CAST")
                    val event = call.arguments as? Map<String, Any>
                    if (event == null) {
                        result.error("bad_arguments", "inject expects a map event", null)
                        return@setMethodCallHandler
                    }
                    val service = MydeskAccessibilityService.instance
                    if (service == null) {
                        result.error(
                            "accessibility_disabled",
                            "mydesk accessibility service is not enabled",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    if (service.inject(event)) {
                        result.success(true)
                    } else {
                        result.error("inject_failed", "event not handled", null)
                    }
                }
                "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled(context))
                "openAccessibilitySettings" -> {
                    val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    context.startActivity(intent)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun isAccessibilityEnabled(context: Context): Boolean {
        if (MydeskAccessibilityService.instance != null) return true
        val manager =
            context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
                ?: return false
        val enabled: List<AccessibilityServiceInfo> =
            manager.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        return enabled.any { it.resolveInfo.serviceInfo.packageName == context.packageName }
    }
}
