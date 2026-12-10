import CoreImage
import ImageIO
import ReplayKit

/// mydesk Broadcast Upload Extension。
///
/// 系统广播开始后，ReplayKit 在本扩展进程里回调画面/音频样本。
/// 本类负责：广播生命周期、把广播状态写进 App Group 共享容器
/// （主 App 的 BroadcastChannelHandler 通过它实现 isBroadcasting）、
/// 帧计数节流回写（供主 App 判断扩展是否真的在收帧），并把最新一帧
/// 以 JPEG 写入 App Group 共享文件 latest_frame.jpg（每 30 帧一写，
/// 主 App 侧 BroadcastChannelHandler.latestFrame 可读到路径与帧号）——
/// 这条“共享文件最新帧”通道是给联调与降级预览用的桥接骨架。
///
/// 尚未接通的一步（见 native/ios/README.md）：把视频帧以实时视频流
/// 转发给主 App 进程里的 flutter_webrtc。ReplayKit 扩展与主 App 是
/// 两个进程，实时帧必须走本地 socket（flutter_webrtc 的 iOS 广播
/// 方案即 socket + Darwin 通知），这一段需要在 Mac/Xcode 上联调后
/// 接入；当前广播只建立会话、状态与最新帧快照，画面不会进入
/// WebRTC 视频轨道，不要对外宣称 iOS 画面已通。
class SampleHandler: RPBroadcastSampleHandler {

    static let latestFrameFileName = "latest_frame.jpg"

    private let ciContext = CIContext(options: nil)

    /// 把一帧像素缓冲编码为 JPEG 写入 App Group 共享容器（原子替换）。
    private func writeLatestFrame(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let container = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier:
                      SampleHandler.appGroupIdentifier)
        else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(image, from: image.extent)
        else { return }
        let target = container.appendingPathComponent(
            SampleHandler.latestFrameFileName)
        let temp = container.appendingPathComponent(
            SampleHandler.latestFrameFileName + ".tmp")
        guard let destination = CGImageDestinationCreateWithURL(
            temp as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return }
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.moveItem(at: temp, to: target)
    }

    /// 与主 App 约定的 App Group（两边 entitlements 都要声明同一个）。
    static let appGroupIdentifier = "group.com.mydesk.mydesk"
    /// 共享状态键：扩展写、主 App 读。
    static let broadcastingKey = "broadcast_active"
    static let frameCountKey = "broadcast_frame_count"

    private var frameCount: Int = 0

    private var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: SampleHandler.appGroupIdentifier)
    }

    private func setBroadcasting(_ active: Bool) {
        let defaults = sharedDefaults
        defaults?.set(active, forKey: SampleHandler.broadcastingKey)
        if !active {
            defaults?.set(0, forKey: SampleHandler.frameCountKey)
        }
        defaults?.synchronize()
        // 通知主 App 状态变化（跨进程 Darwin 通知）。
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("com.mydesk.broadcast.stateChanged" as CFString),
            nil, nil, true)
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        frameCount = 0
        setBroadcasting(true)
    }

    override func broadcastPaused() {
        // 保持 broadcasting=true：暂停只是暂时不出帧，广播会话还在。
    }

    override func broadcastResumed() {
    }

    override func broadcastFinished() {
        setBroadcasting(false)
    }

    override func processSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        with sampleBufferType: RPSampleBufferType
    ) {
        switch sampleBufferType {
        case .video:
            frameCount += 1
            // 每 30 帧回写一次计数并更新最新帧快照，避免每帧刷共享容器。
            if frameCount % 30 == 0 {
                sharedDefaults?.set(frameCount, forKey: SampleHandler.frameCountKey)
                writeLatestFrame(sampleBuffer)
            }
            // TODO(实时帧转发): 在此把 CMSampleBuffer 经本地 socket 送给
            // 主 App 的 flutter_webrtc 捕获器（需 Mac 联调）。
            // 接入前广播只建立会话、状态与最新帧快照，画面不进 WebRTC 轨道。
        case .audioApp, .audioMic:
            // mydesk 只共享画面，音频样本直接丢弃。
            break
        @unknown default:
            break
        }
    }
}
