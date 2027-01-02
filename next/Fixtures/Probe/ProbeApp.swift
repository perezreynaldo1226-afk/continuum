// Probe: a test app for what hosted apps need from Continuum. At launch it records, in Documents/probe.json:
// where its settings are saved, its app group folder, the audio session, and Picture in Picture with a short
// video it makes itself. CONTINUUM_PROBE_ASK=camera|photos (passed through by the test) asks for that permission.
import AVFoundation
import AVKit
import BackgroundTasks
import Photos
import SwiftUI
import WebKit
import UserNotifications

@main
struct ProbeApp: App {
    @StateObject private var probe = Probe()
    init() {
        // Background refresh, registered at launch as apps do; the result goes in Documents/background.txt.
        if ProcessInfo.processInfo.environment["CONTINUUM_PROBE_BACKGROUND"] == "1" {
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: "org.example.probe.refresh", using: nil) { task in
                task.setTaskCompleted(success: true)
            }
            var submitted = "not tried"
            do { try BGTaskScheduler.shared.submit(BGAppRefreshTaskRequest(identifier: "org.example.probe.refresh")); submitted = "yes" }
            catch { submitted = "refused (\((error as NSError).code))" }
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try? "registered: \(registered), submitted: \(submitted)".write(to: documents.appendingPathComponent("background.txt"), atomically: true, encoding: .utf8)
        }
    }
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Probe").font(.title)
                Text(probe.status).font(.footnote).multilineTextAlignment(.center)
                PlayerLayerView(player: probe.player, onLayer: probe.attach)
                    .frame(width: 240, height: 135)
                // For a phone, where there are no launch settings: checks started by hand.
                Button("Remind Me in 20 Seconds") { Task { await probe.remindSoon() } }
                Text(probe.reminderNote).font(.footnote)
            }
            .onOpenURL { probe.opened($0) }
            .padding()
            .task { await probe.run() }
        }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let onLayer: (AVPlayerLayer) -> Void
    func makeUIView(context: Context) -> PlayerUIView { let v = PlayerUIView(); v.layer2.player = player; onLayer(v.layer2); return v }
    func updateUIView(_ view: PlayerUIView, context: Context) {}
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var layer2: AVPlayerLayer { layer as! AVPlayerLayer }
}

@MainActor
final class Probe: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var status = "Checking…"
    let player = AVPlayer()
    private var pip: AVPictureInPictureController?
    private var layerReady: AVPlayerLayer?
    private var report: [String: Any] = [:]
    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    func attach(_ layer: AVPlayerLayer) { layerReady = layer }

    @Published var reminderNote = ""

    /// Asks for permission if needed, then schedules a reminder; tapping it should open Probe.
    func remindSoon() async {
        let center = UNUserNotificationCenter.current()
        center.delegate = ReminderTaps.shared
        let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        let content = UNMutableNotificationContent(); content.title = "Probe"; content.body = "Tap to open Probe."
        do {
            try await center.add(UNNotificationRequest(identifier: "probe.soon", content: content,
                                                       trigger: UNTimeIntervalNotificationTrigger(timeInterval: 20, repeats: false)))
            reminderNote = allowed ? "Scheduled. Leave Probe (swipe home) and wait." : "Notifications aren't allowed."
        } catch { reminderNote = "Couldn't schedule: \(error.localizedDescription)" }
    }

    /// A file given to Probe while it runs (shared to Continuum).
    func opened(_ url: URL) {
        report["openedFile"] = url.lastPathComponent
        status = "Opened \(url.lastPathComponent)\n" + status
        save()
    }

    private func save() {
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: documents.appendingPathComponent("probe.json"))
        status = report.keys.sorted().map { "\($0): \(report[$0]!)" }.joined(separator: "\n")
    }

    func run() async {
        report["me"] = Bundle.main.bundleIdentifier ?? "?"
        report["home"] = NSHomeDirectory()
        // Settings: written here, then looked for on disk by the test.
        let count = UserDefaults.standard.integer(forKey: "probe.opens") + 1
        UserDefaults.standard.set(count, forKey: "probe.opens")
        report["settingsOpens"] = count
        let suite = UserDefaults(suiteName: "group.org.example.probe")
        suite?.set("shared-\(count)", forKey: "probe.shared")
        report["groupSettings"] = suite?.string(forKey: "probe.shared") ?? "none"
        // The Core Foundation way of saving settings, for "this app": counts on like settingsOpens, and must land
        // in the same place (the hosted app's own settings, not Continuum's).
        let cfKey = "probe.cfOpens" as CFString
        let cfCount = ((CFPreferencesCopyAppValue(cfKey, kCFPreferencesCurrentApplication) as? Int) ?? 0) + 1
        CFPreferencesSetAppValue(cfKey, cfCount as CFNumber, kCFPreferencesCurrentApplication)
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        report["cfOpens"] = cfCount
        report["cfSeenByDefaults"] = UserDefaults.standard.integer(forKey: "probe.cfOpens")
        // App group folder.
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.org.example.probe") {
            let file = group.appendingPathComponent("shared.txt")
            let before = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? "opened \(count)".write(to: file, atomically: true, encoding: .utf8)
            report["groupFolder"] = group.path
            report["groupFileBefore"] = before
        } else {
            report["groupFolder"] = "none"
        }
        // Audio session, as a player app sets it.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            report["audioSession"] = "playback active"
        } catch { report["audioSession"] = "failed: \(error.localizedDescription)" }
        report["pipSupported"] = AVPictureInPictureController.isPictureInPictureSupported()
        // The shape and look it actually got (its Info.plist may ask for landscape only, or dark).
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene, let window = scene.windows.first {
            report["window"] = window.bounds.width > window.bounds.height ? "landscape" : "portrait"
            report["look"] = window.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        }
        // Reminders (CONTINUUM_PROBE_REMINDERS=1): schedules one, then reports what it can see, clears all it can,
        // and reports again; =add only schedules one.
        if let mode = ProcessInfo.processInfo.environment["CONTINUUM_PROBE_REMINDERS"] {
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent(); content.title = "Probe"
            try? await center.add(UNNotificationRequest(identifier: "probe.daily", content: content,
                                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false)))
            try? await Task.sleep(for: .seconds(1))
            report["remindersSeen"] = await center.pendingNotificationRequests().map(\.identifier).sorted().joined(separator: ",")
            if mode == "1" {
                center.removeAllPendingNotificationRequests()
                try? await Task.sleep(for: .seconds(1))
                report["remindersAfterClearing"] = await center.pendingNotificationRequests().map(\.identifier).sorted().joined(separator: ",")
            }
        }
        // Web data: the cookies it finds (set by another hosted app, they'd show here), then one of its own;
        // and where its caches go.
        let site = URL(string: "https://probe.example")!
        report["cookiesSeen"] = (HTTPCookieStorage.shared.cookies(for: site) ?? []).map { "\($0.name)=\($0.value)" }.sorted().joined(separator: ",")
        HTTPCookieStorage.shared.setCookie(HTTPCookie(properties: [.name: "owner", .value: Bundle.main.bundleIdentifier ?? "?", .domain: "probe.example",
                                                                   .path: "/", .expires: Date().addingTimeInterval(86400)])!)
        report["cachesFolder"] = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].path
        let web = await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter { $0.domain.contains("probe.example") }
        report["webCookiesSeen"] = web.map { "\($0.name)=\($0.value)" }.sorted().joined(separator: ",")
        await WKWebsiteDataStore.default().httpCookieStore.setCookie(HTTPCookie(properties: [.name: "webowner", .value: Bundle.main.bundleIdentifier ?? "?",
                                                                                              .domain: "probe.example", .path: "/", .expires: Date().addingTimeInterval(86400)])!)
        report["background"] = (try? String(contentsOf: documents.appendingPathComponent("background.txt"), encoding: .utf8)) ?? "not asked"
        save()
        switch ProcessInfo.processInfo.environment["CONTINUUM_PROBE_ASK"] {
        case "camera":
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            report["camera"] = granted ? "granted" : "denied"; save()
        case "photos":
            let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            report["photos"] = "\(s.rawValue)"; save()
        default:
            await pictureInPicture()
        }
    }

    private func pictureInPicture() async {
        guard let url = await Self.makeVideo(in: documents) else { report["pip"] = "no video"; save(); return }
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.play()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let layer = layerReady, let controller = AVPictureInPictureController(playerLayer: layer) else {
            report["pip"] = "no controller"; save(); return
        }
        controller.delegate = self
        pip = controller
        for _ in 0..<20 where !controller.isPictureInPicturePossible { try? await Task.sleep(nanoseconds: 250_000_000) }
        report["pipPossible"] = controller.isPictureInPicturePossible
        controller.startPictureInPicture()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        report["pipActive"] = controller.isPictureInPictureActive
        save()
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in self.report["pipError"] = "\(error.localizedDescription)"; self.save() }
    }

    /// Four seconds of changing colour, written with AVAssetWriter.
    static func makeVideo(in folder: URL) async -> URL? {
        let url = folder.appendingPathComponent("probe.mp4")
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<120 {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 10_000_000) }
            guard let pool = adaptor.pixelBufferPool else { return nil }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let shade = UInt8(frame * 2 % 255)
            for i in stride(from: 0, to: CVPixelBufferGetBytesPerRow(buffer) * 180, by: 4) { base[i] = shade; base[i + 1] = 255 - shade; base[i + 2] = 128; base[i + 3] = 255 }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }
}

/// Records a tap on Probe's own reminder, where a person can see it.
final class ReminderTaps: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ReminderTaps()
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? "tapped \(response.notification.request.identifier) at \(Date())".write(to: documents.appendingPathComponent("reminder-tap.txt"), atomically: true, encoding: .utf8)
        DispatchQueue.main.async { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController?
            .present({ let a = UIAlertController(title: "Probe got the tap", message: response.notification.request.identifier, preferredStyle: .alert)
                       a.addAction(UIAlertAction(title: "OK", style: .default)); return a }(), animated: true) }
        completion()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) { completion([.banner, .sound]) }
}
