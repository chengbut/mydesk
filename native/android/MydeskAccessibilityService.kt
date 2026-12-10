package com.mydesk.mydesk

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import kotlin.math.abs

/// mydesk 无障碍服务：把远端输入事件（与 Windows SendInput 插件同一套
/// 协议，见 lib/services/input_injector.dart）转成本机手势/全局动作。
///
/// Android 没有系统级鼠标光标，映射规则：
/// - mouse move：仅在 down..up 的连续笔画期间有意义（拖动），单独 move 接受但不动作
/// - mouse click：left/middle = 点按，right = 长按（Android 惯例的“右键菜单”）
/// - mouse down/move/up：API 26+ 用 GestureDescription 连续笔画实现按下拖动释放；
///   API 26 以下退化为：down 记点、up 在该点点按
/// - mouse wheel：以事件点为中心的纵向滑动，deltaY 正 = 向上滚（手指上滑）
/// - key：只支持能映射到全局动作/焦点节点的键（Back/Home/Recents/Enter 等），
///   其余返回 false；带 text 的 key 与 kind=text 走焦点输入框 ACTION_SET_TEXT（追加）
///
/// 服务实例通过 [instance] 暴露给 InputChannelHandler；未启用时 instance 为 null，
/// 通道层据此报错 accessibility_disabled，Dart 端据此引导用户去开无障碍。
class MydeskAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile
        var instance: MydeskAccessibilityService? = null
            private set
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // 注入不需要监听事件；声明里仍保留基础事件类型以满足系统要求。
    }

    override fun onInterrupt() {
        stroke = null
    }

    // ---- 连续笔画状态（down/move/up） ----
    private var stroke: GestureDescription.StrokeDescription? = null
    private var strokeTimeMs: Long = 0
    private var lastX: Float = 0f
    private var lastY: Float = 0f

    /// 执行一个协议事件。返回是否已处理（手势被系统接受/动作已执行）。
    fun inject(event: Map<*, *>): Boolean {
        val kind = (event["kind"] as? String)?.lowercase() ?: return false
        val type = (event["type"] as? String)?.lowercase() ?: ""
        return when (kind) {
            "mouse" -> injectMouse(event, type)
            "key", "keyboard" -> injectKey(event, type)
            "text" -> (event["text"] as? String)?.let { appendText(it) } ?: false
            else -> false
        }
    }

    private fun number(event: Map<*, *>, key: String): Double? =
        (event[key] as? Number)?.toDouble()

    private fun screenPoint(event: Map<*, *>): Pair<Float, Float>? {
        val nx = number(event, "x") ?: return null
        val ny = number(event, "y") ?: return null
        val metrics = resources.displayMetrics
        val x = (nx.coerceIn(0.0, 1.0) * metrics.widthPixels).toFloat()
        val y = (ny.coerceIn(0.0, 1.0) * metrics.heightPixels).toFloat()
        return x to y
    }

    private fun dispatch(strokeToSend: GestureDescription.StrokeDescription): Boolean {
        val gesture = GestureDescription.Builder().addStroke(strokeToSend).build()
        return dispatchGesture(gesture, null, null)
    }

    private fun tap(x: Float, y: Float, durationMs: Long): Boolean {
        val path = Path().apply { moveTo(x, y) }
        return dispatch(GestureDescription.StrokeDescription(path, 0, durationMs))
    }

    private fun injectMouse(event: Map<*, *>, type: String): Boolean {
        val (x, y) = screenPoint(event) ?: return type == "move"
        when (type) {
            "move" -> {
                val current = stroke ?: return true // 无光标，单独 move 无动作
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
                val path = Path().apply {
                    moveTo(lastX, lastY)
                    lineTo(x, y)
                }
                val next = current.continueStroke(path, strokeTimeMs, 50, true)
                strokeTimeMs += 50
                lastX = x
                lastY = y
                stroke = next
                return dispatch(next)
            }
            "down" -> {
                lastX = x
                lastY = y
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                    return true // 低版本退化：等 up 时点按
                }
                val path = Path().apply { moveTo(x, y) }
                val start = GestureDescription.StrokeDescription(path, 0, 50, true)
                strokeTimeMs = 50
                stroke = start
                return dispatch(start)
            }
            "up" -> {
                val current = stroke
                stroke = null
                if (current == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                    return tap(x, y, 50)
                }
                val path = Path().apply {
                    moveTo(lastX, lastY)
                    lineTo(x, y)
                }
                return dispatch(current.continueStroke(path, strokeTimeMs, 10, false))
            }
            "click" -> {
                val button = (event["button"] as? String)?.lowercase() ?: "left"
                // 右键在 Android 上没有对应概念，映射为长按（弹上下文菜单）。
                return tap(x, y, if (button == "right") 600 else 50)
            }
            "wheel", "scroll" -> {
                val deltaY = number(event, "deltaY") ?: number(event, "delta") ?: 0.0
                val deltaX = number(event, "deltaX") ?: 0.0
                if (deltaY == 0.0 && deltaX == 0.0) return false
                val metrics = resources.displayMetrics
                // 以主导方向滑动：纵向用 deltaY，横向用 deltaX。
                // deltaY 正 = 向上滚 → 内容上移 → 手指上滑（终点在上方）。
                val vertical = abs(deltaY) >= abs(deltaX)
                val distY = metrics.heightPixels * 0.25f
                val distX = metrics.widthPixels * 0.25f
                val endX = if (vertical) x else x - distX * sign(deltaX)
                val endY = if (vertical) y - distY * sign(deltaY) else y
                val path = Path().apply {
                    moveTo(x, y)
                    lineTo(
                        endX.coerceIn(0f, metrics.widthPixels.toFloat()),
                        endY.coerceIn(0f, metrics.heightPixels.toFloat()),
                    )
                }
                return dispatch(GestureDescription.StrokeDescription(path, 0, 300))
            }
            else -> return false
        }
    }

    private fun sign(v: Double): Float = when {
        v > 0 -> 1f
        v < 0 -> -1f
        else -> 0f
    }

    private fun injectKey(event: Map<*, *>, type: String): Boolean {
        val text = event["text"] as? String
        if (!text.isNullOrEmpty()) return appendText(text)
        // modifiers（ctrl/alt/shift/meta）：Android 无障碍没有系统级
        // 按键注入通道，组合键无法真实合成——这是系统限制，产品层已
        // 明示。能映射到全局动作的键（Back/Home 等）忽略修饰键照常执行，
        // 其余组合键返回 false，由 Dart 层把失败回传主控端提示。
        val key = (event["key"] as? String)?.lowercase() ?: return false
        // Android 无法“按住”系统键，down/up 单独出现时只在 up/press 执行一次。
        if (type == "down") return true
        return when (key) {
            "back", "escape", "esc" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "recents", "app_switch" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "notifications" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            "power" ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
                } else {
                    false
                }
            "enter", "return" -> clickFocusedNode()
            else -> false
        }
    }

    /// Enter 的近似：点按当前输入焦点节点（按钮/输入框确认）。
    private fun clickFocusedNode(): Boolean {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: return false
        val ok = node.performAction(AccessibilityNodeInfo.ACTION_CLICK)
        node.recycle()
        return ok
    }

    /// 把文本追加到当前焦点输入框（远端打字）。替换式 SET_TEXT 会清掉
    /// 已有内容，所以先读现值再拼。
    private fun appendText(text: String): Boolean {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: return false
        val existing = node.text?.toString() ?: ""
        val args = Bundle().apply {
            putCharSequence(
                AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                existing + text,
            )
        }
        val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        node.recycle()
        return ok
    }
}
