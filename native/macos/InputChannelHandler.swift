import ApplicationServices
import Cocoa
import CoreGraphics
import FlutterMacOS

/// Dart 平台通道 `mydesk/input` 的 macOS 端（与 Windows SendInput 插件、
/// Android 无障碍服务同名同协议，见 lib/services/input_injector.dart）：
/// - `inject`：参数是事件 Map，用 CGEvent 合成鼠标/键盘事件并投递到
///   `.cghidEventTap`。
/// - 其余方法不实现：Dart 端的 `isAccessibilityEnabled` /
///   `openAccessibilitySettings` 是 Android 专用语义，非 Android 平台
///   按约定走 MissingPluginException 返回 false / 静默忽略（与 Windows
///   插件行为一致）。macOS 的辅助功能权限状态在本文件内部用
///   `AXIsProcessTrusted()` 检查，未授权时 inject 回
///   error(accessibility_not_granted)，Dart 端会静默吞掉（不打断会话），
///   授权方法见 native/macos/README.md。
///
/// 事件协议（与 Windows/Android 实现保持一致）：
/// - 鼠标 `{kind: 'mouse', type: 'move'|'down'|'up'|'click'|'wheel',
///   x: 0~1, y: 0~1, button: 'left'|'right'|'middle'（或数字 0/1/2），
///   deltaY/deltaX: 滚轮格数（wheel 时，正 deltaY 为向上滚）}`
///   坐标以主显示器为基准（CGDisplayBounds(main)，左上原点）。
/// - 键盘 `{kind: 'key', type: 'down'|'up'|'press'（默认 press），
///   key: 键名，或 vk: Windows 虚拟键码，或 text: 要输入的文本，
///   modifiers: ['ctrl'|'shift'|'alt'|'option'|'cmd'|'meta', ...]
///   （也接受单个字符串）}`
/// - 文本 `{kind: 'text', text: '...'}`（按 Unicode 直接输入，绕过布局）
///
/// 注意：本文件未经 Mac/Xcode 编译验证（开发机无 macOS 环境），
/// 首次在 Mac 上构建时需按 README 的清单核对。
public class InputChannelHandler: NSObject {

    private static var channel: FlutterMethodChannel?

    public static func register(messenger: FlutterBinaryMessenger) {
        if channel != nil { return }
        let channel = FlutterMethodChannel(
            name: "mydesk/input", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            guard call.method == "inject" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let event = call.arguments as? [String: Any] else {
                result(FlutterError(
                    code: "bad_arguments",
                    message: "inject expects a map event", details: nil))
                return
            }
            if InputInjector.inject(event: event) {
                result(true)
            } else if !AXIsProcessTrusted() {
                result(FlutterError(
                    code: "accessibility_not_granted",
                    message: "macOS Accessibility permission is not granted; "
                        + "CGEvent injection is dropped by the system",
                    details: nil))
            } else {
                result(FlutterError(
                    code: "inject_failed",
                    message: "event not handled", details: nil))
            }
        }
        self.channel = channel
    }
}

enum InputInjector {

    // MARK: - 通用取值（Dart 数字可能是 Int 或 Double，都接受）

    private static func string(_ event: [String: Any], _ key: String) -> String? {
        return event[key] as? String
    }

    private static func number(_ event: [String: Any], _ key: String) -> Double? {
        if let value = event[key] as? Double { return value }
        if let value = event[key] as? Int { return Double(value) }
        if let value = event[key] as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func post(_ event: CGEvent?) {
        event?.post(tap: .cghidEventTap)
    }

    // MARK: - 修饰键

    /// 解析 `modifiers` 字段（字符串列表或单个字符串）为 CGEventFlags。
    /// 名称不区分大小写：ctrl/control、shift、alt/option/opt、
    /// cmd/command/meta/super/win。
    private static func modifierFlags(_ event: [String: Any]) -> CGEventFlags {
        var names: [String] = []
        if let list = event["modifiers"] as? [String] {
            names = list
        } else if let list = event["modifiers"] as? [Any] {
            names = list.compactMap { $0 as? String }
        } else if let single = event["modifiers"] as? String {
            names = [single]
        }
        var flags = CGEventFlags()
        for raw in names {
            switch raw.lowercased() {
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "shift":
                flags.insert(.maskShift)
            case "alt", "option", "opt":
                flags.insert(.maskAlternate)
            case "cmd", "command", "meta", "super", "win":
                flags.insert(.maskCommand)
            default:
                break
            }
        }
        return flags
    }

    /// 单个修饰键名 → 它自己的 flag（按键本身是修饰键时用）。
    private static func flag(forModifierKey name: String) -> CGEventFlags? {
        switch name {
        case "ctrl", "control", "controlleft", "controlright":
            return .maskControl
        case "shift", "shiftleft", "shiftright":
            return .maskShift
        case "alt", "option", "altleft", "altright",
             "optionleft", "optionright":
            return .maskAlternate
        case "cmd", "command", "meta", "super", "win",
             "commandleft", "commandright":
            return .maskCommand
        case "capslock":
            return .maskAlphaShift
        default:
            return nil
        }
    }

    // MARK: - 入口

    static func inject(event: [String: Any]) -> Bool {
        guard let kind = string(event, "kind")?.lowercased() else {
            return false
        }
        let type = string(event, "type")?.lowercased() ?? ""
        switch kind {
        case "mouse":
            return injectMouse(event: event, type: type)
        case "key", "keyboard":
            return injectKey(event: event, type: type.isEmpty ? "press" : type)
        case "text":
            guard let text = string(event, "text") else { return false }
            return injectText(text)
        default:
            return false
        }
    }

    // MARK: - 鼠标

    /// 归一化坐标（0~1，左上原点）→ 主显示器的全局 CG 坐标。
    private static func screenPoint(_ event: [String: Any]) -> CGPoint? {
        guard let nx = number(event, "x"), let ny = number(event, "y") else {
            return nil
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cx = min(1.0, max(0.0, nx))
        let cy = min(1.0, max(0.0, ny))
        return CGPoint(
            x: bounds.minX + cx * bounds.width,
            y: bounds.minY + cy * bounds.height)
    }

    private static func mouseButton(_ event: [String: Any]) -> CGMouseButton {
        if let name = string(event, "button")?.lowercased() {
            switch name {
            case "right", "secondary": return .right
            case "middle": return .center
            default: return .left
            }
        }
        if let index = number(event, "button") {
            if index == 1 { return .center }
            if index == 2 { return .right }
        }
        return .left
    }

    private static func mouseEvent(
        _ type: CGEventType, at point: CGPoint, button: CGMouseButton,
        flags: CGEventFlags
    ) -> CGEvent? {
        let event = CGEvent(
            mouseEventSource: nil, mouseType: type,
            mouseCursorPosition: point, mouseButton: button)
        event?.flags = flags
        return event
    }

    private static func injectMouse(event: [String: Any], type: String) -> Bool {
        let flags = modifierFlags(event)
        let button = mouseButton(event)
        switch type {
        case "move":
            guard let point = screenPoint(event) else { return false }
            post(mouseEvent(.mouseMoved, at: point, button: button, flags: flags))
            return true
        case "down", "up", "click":
            // 无坐标时用当前光标位置（与 Windows 实现的“有坐标才先移动”一致的近似）。
            let point = screenPoint(event) ?? currentCursorPosition()
            let downType: CGEventType
            let upType: CGEventType
            switch button {
            case .right:
                downType = .rightMouseDown; upType = .rightMouseUp
            case .center:
                downType = .otherMouseDown; upType = .otherMouseUp
            default:
                downType = .leftMouseDown; upType = .leftMouseUp
            }
            if screenPoint(event) != nil {
                post(mouseEvent(.mouseMoved, at: point, button: button, flags: flags))
            }
            if type == "down" || type == "click" {
                post(mouseEvent(downType, at: point, button: button, flags: flags))
            }
            if type == "up" || type == "click" {
                post(mouseEvent(upType, at: point, button: button, flags: flags))
            }
            return true
        case "wheel", "scroll":
            // deltaY/deltaX 单位是滚轮格数；正 deltaY 向上滚（与 Windows
            // 约定一致，CGEvent 的 line 单位正值同样表示向上滚）。
            var deltaY = number(event, "deltaY") ?? number(event, "delta") ?? 0
            var deltaX = number(event, "deltaX") ?? 0
            if deltaY == 0 && deltaX == 0 { return false }
            if let point = screenPoint(event) {
                post(mouseEvent(
                    .mouseMoved, at: point, button: button, flags: flags))
            }
            // 格数可能是小数（触控板风格），放大到像素级平滑滚动太
            // 主观，这里按格取整到 line 单位，保持与 Windows 一致。
            deltaY = deltaY.rounded()
            deltaX = deltaX.rounded()
            if deltaY == 0 && deltaX == 0 { return false }
            let wheel = CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                wheel1: Int32(deltaY), wheel2: Int32(deltaX), wheel3: 0)
            wheel?.flags = flags
            post(wheel)
            return true
        default:
            return false
        }
    }

    private static func currentCursorPosition() -> CGPoint {
        return CGEvent(source: nil)?.location ?? .zero
    }

    // MARK: - 键盘

    /// 键名 → macOS 虚拟键码（ANSI 布局，kVK_* 常量值）。
    /// 未知键名返回 nil。字母/数字按 ANSI 位置映射，与 Windows 实现
    /// “单字符按布局近似、精确字符走 text”的取舍一致。
    private static func keyCode(forName rawName: String) -> CGKeyCode? {
        if rawName.count == 1 {
            let c = rawName.lowercased()
            if let code = ansiSingleChar[c] { return code }
            return nil
        }
        let name = rawName.lowercased()
        // F1..F24（F13 起在表里，F21+ 无对应键码）
        if name.hasPrefix("f"), let n = Int(name.dropFirst()), (1...20).contains(n) {
            return functionKeys[n]
        }
        return namedKeys[name]
    }

    private static let ansiSingleChar: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26,
        "8": 28, "9": 25, "0": 29,
        "=": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42,
        ",": 43, "/": 44, ".": 47, "`": 50, " ": 49,
    ]

    private static let functionKeys: [Int: CGKeyCode] = [
        1: 122, 2: 120, 3: 99, 4: 118, 5: 96, 6: 97, 7: 98, 8: 100,
        9: 101, 10: 109, 11: 103, 12: 111, 13: 105, 14: 107, 15: 113,
        16: 106, 17: 64, 18: 79, 19: 80, 20: 90,
    ]

    private static let namedKeys: [String: CGKeyCode] = [
        "enter": 36, "return": 36,
        "escape": 53, "esc": 53,
        "backspace": 51, "tab": 48, "space": 49,
        "shift": 56, "shiftleft": 56, "shiftright": 60,
        "control": 59, "ctrl": 59,
        "controlleft": 59, "controlright": 62,
        "alt": 58, "option": 58, "altleft": 58, "altright": 61,
        "optionleft": 58, "optionright": 61,
        "meta": 55, "cmd": 55, "command": 55, "win": 55, "super": 55,
        "commandleft": 55, "commandright": 54,
        "capslock": 57,
        "insert": 114, "help": 114,  // Mac 键盘无 Insert，Help 键同键码
        "delete": 117, "del": 117, "forwarddelete": 117,
        "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121,
        "arrowleft": 123, "left": 123,
        "arrowright": 124, "right": 124,
        "arrowup": 126, "up": 126,
        "arrowdown": 125, "down": 125,
        "fn": 63, "printscreen": 105,  // 无对应键，近似到 F13（截图实际靠快捷键组合）
        "pause": 113,  // 近似到 F15
    ]

    /// Windows 虚拟键码（vk 字段）→ macOS 虚拟键码。
    /// 字母/数字 VK 与字符一致，走键名表；其余按常用键逐一对应。
    private static func keyCode(forWindowsVK vk: Int) -> CGKeyCode? {
        switch vk {
        case 0x41...0x5A, 0x30...0x39:  // A-Z, 0-9
            let ch = Character(UnicodeScalar(UInt8(vk))).lowercased()
            return ansiSingleChar[ch]
        case 0x70...0x83:  // F1..F20
            return functionKeys[vk - 0x70 + 1]
        default:
            break
        }
        let table: [Int: CGKeyCode] = [
            0x08: 51,   // VK_BACK
            0x09: 48,   // VK_TAB
            0x0D: 36,   // VK_RETURN
            0x10: 56,   // VK_SHIFT
            0x11: 59,   // VK_CONTROL
            0x12: 58,   // VK_MENU (Alt)
            0x14: 57,   // VK_CAPITAL
            0x1B: 53,   // VK_ESCAPE
            0x20: 49,   // VK_SPACE
            0x21: 116,  // VK_PRIOR (PageUp)
            0x22: 121,  // VK_NEXT (PageDown)
            0x23: 119,  // VK_END
            0x24: 115,  // VK_HOME
            0x25: 123,  // VK_LEFT
            0x26: 126,  // VK_UP
            0x27: 124,  // VK_RIGHT
            0x28: 125,  // VK_DOWN
            0x2D: 114,  // VK_INSERT
            0x2E: 117,  // VK_DELETE
            0x5B: 55,   // VK_LWIN → Command
            0x5C: 54,   // VK_LWIN/RWIN → 右 Command
            0xA0: 56,   // VK_LSHIFT
            0xA1: 60,   // VK_RSHIFT
            0xA2: 59,   // VK_LCONTROL
            0xA3: 62,   // VK_RCONTROL
            0xA4: 58,   // VK_LMENU
            0xA5: 61,   // VK_RMENU
        ]
        return table[vk]
    }

    private static func keyEvent(
        _ code: CGKeyCode, down: Bool, flags: CGEventFlags
    ) -> CGEvent? {
        let event = CGEvent(
            keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        return event
    }

    private static func injectKey(event: [String: Any], type: String) -> Bool {
        if let text = string(event, "text"), !text.isEmpty {
            return injectText(text)
        }

        var code: CGKeyCode?
        var keyName = ""
        if let vkValue = number(event, "vk"), vkValue > 0, vkValue <= 0xFF {
            code = keyCode(forWindowsVK: Int(vkValue))
        } else if let name = string(event, "key") {
            keyName = name.lowercased()
            code = keyCode(forName: name)
        }
        guard let keyCode = code else { return false }

        var flags = modifierFlags(event)
        // 按键本身是修饰键时，down 事件要带上自己的 flag、up 事件要
        // 去掉，目标 App 才认（与真实键盘的 flagsChanged 语义近似；
        // 这里仍用普通键盘事件投递，个别 App 可能只认 flagsChanged，
        // 属待 Mac 验证项，见 README）。
        if let own = flag(forModifierKey: keyName) {
            if type == "down" || type == "press" {
                flags.insert(own)
            }
            if type == "up" {
                flags.remove(own)
            }
        }

        switch type {
        case "down":
            post(keyEvent(keyCode, down: true, flags: flags))
        case "up":
            post(keyEvent(keyCode, down: false, flags: flags))
        case "press":
            post(keyEvent(keyCode, down: true, flags: flags))
            // press 的 up 事件不应再带“按键本身是修饰键”的 flag。
            var upFlags = flags
            if let own = flag(forModifierKey: keyName) {
                upFlags.remove(own)
            }
            post(keyEvent(keyCode, down: false, flags: upFlags))
        default:
            return false
        }
        return true
    }

    /// 按 Unicode 直接输入（绕过键盘布局）：逐个 UTF-16 码元设置
    /// CGEvent 的 Unicode 字符串，代理对由系统重组（与 Windows
    /// KEYEVENTF_UNICODE 做法一致）。
    private static func injectText(_ text: String) -> Bool {
        if text.isEmpty { return false }
        for unit in text.utf16 {
            for down in [true, false] {
                guard let event = CGEvent(
                    keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                else { return false }
                var unit = unit
                event.keyboardSetUnicodeString(
                    stringLength: 1, unicodeString: &unit)
                post(event)
            }
        }
        return true
    }
}
