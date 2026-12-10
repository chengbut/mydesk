import Flutter
import ReplayKit
import UIKit

/// Dart 平台通道 `mydesk/broadcast` 的 iOS 端
/// （见 lib/services/screen_broadcast.dart）：
/// - `startBroadcast`：呈现 RPSystemBroadcastPickerView 让用户选择
///   mydesk 广播扩展并开始广播。系统没有“程序化开始广播”的 API，
///   做法是把 picker 放进窗口并触发它内部按钮的点击，等效用户点按。
///   返回 true 只表示选择器已触发，不表示用户已确认。
/// - `isBroadcasting`：读 App Group 共享状态（扩展在广播开始/结束时
///   写 `broadcast_active`）。
public class BroadcastChannelHandler: NSObject {

    /// 与扩展约定的 App Group（见 BroadcastUploadExtension/SampleHandler.swift）。
    static let appGroupIdentifier = "group.com.mydesk.mydesk"
    static let broadcastingKey = "broadcast_active"
    /// 广播扩展的 bundle id（App bundle id + 后缀，Xcode 建 target 时保持一致）。
    static let broadcastExtensionBundleId = "com.mydesk.mydesk.BroadcastUploadExtension"

    private static var pickerView: RPSystemBroadcastPickerView?

    public static func register(messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(
            name: "mydesk/broadcast", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "startBroadcast":
                startBroadcast(result: result)
            case "isBroadcasting":
                let active = UserDefaults(suiteName: appGroupIdentifier)?
                    .bool(forKey: broadcastingKey) ?? false
                result(active)
            case "latestFrame":
                // 扩展写入的最新帧快照（联调用）：路径 + 已收帧数。
                let defaults = UserDefaults(suiteName: appGroupIdentifier)
                let count = defaults?.integer(forKey: "broadcast_frame_count") ?? 0
                var path: String? = nil
                if let container = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
                    let file = container.appendingPathComponent("latest_frame.jpg")
                    if FileManager.default.fileExists(atPath: file.path) {
                        path = file.path
                    }
                }
                result(["path": path as Any, "frameCount": count])
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private static func startBroadcast(result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            if #available(iOS 12.0, *) {
                let picker = pickerView ?? makePicker()
                guard let picker = picker else {
                    result(false)
                    return
                }
                pickerView = picker
                // picker 必须在视图层级里，它内部的按钮才可点。
                if picker.superview == nil,
                   let window = keyWindow() {
                    picker.frame = CGRect(x: -100, y: -100, width: 44, height: 44)
                    picker.alpha = 0.01
                    window.addSubview(picker)
                }
                if let button = firstButton(in: picker) {
                    button.sendActions(for: .allTouchEvents)
                    result(true)
                } else {
                    result(false)
                }
            } else {
                result(false)
            }
        }
    }

    @available(iOS 12.0, *)
    private static func makePicker() -> RPSystemBroadcastPickerView? {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = broadcastExtensionBundleId
        picker.showsMicrophoneButton = false
        return picker
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    /// RPSystemBroadcastPickerView 内部是一个 UIButton，递归找出来。
    private static func firstButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton {
                return button
            }
            if let nested = firstButton(in: subview) {
                return nested
            }
        }
        return nil
    }
}
