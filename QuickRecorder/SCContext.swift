//
//  SCContext.swift
//  QuickRecorder
//
//  Created by apple on 2024/4/16.
//

import AVFAudio
import AVFoundation
import Foundation
import ScreenCaptureKit
import UserNotifications
import SwiftLAME
import SwiftUI
import AECAudioStream
import os

class SCContext {
    static var trimingList = [URL]()
    static var firstFrame: CMSampleBuffer?
    static var autoStop = 0
    static var recordCam = ""
    static var recordDevice = ""
    static var captureSession: AVCaptureSession!
    static var previewSession: AVCaptureSession!
    static var frameCache: CMSampleBuffer?
    static var filter: SCContentFilter?
    static var isMagnifierEnabled = false
    static var saveFrame = false
    static var isPaused = false
    static var isResume = false
    static var isSkipFrame = false
    static var lastPTS: CMTime?
    static var lastMicPTS: CMTime?
    static var timeOffset = CMTimeMake(value: 0, timescale: 0)
    static var screenArea: NSRect?
    static let audioEngine = AVAudioEngine()
    static let AECEngine = AECAudioStream(sampleRate: 48000)
    static var backgroundColor: CGColor = CGColor.black
    static var filePath: String!
    static var filePath1: String!
    static var filePath2: String!
    static var audioFile: AVAudioFile?
    static var audioFile2: AVAudioFile?
    static var audioWriteFailed = false
    static var vW: AVAssetWriter!
    static var vwInput, awInput, micInput: AVAssetWriterInput!
    static var writeFailureHandled = false
    // Every writer interaction happens on this queue: ScreenCaptureKit delivers its samples
    // here, and the mic queues enter it to append. That makes session start, appends, and
    // finalization mutually ordered instead of racing across capture threads.
    static let writerQueue = DispatchQueue(label: "com.lihaoyun6.QuickRecorder.writer")
    // The append gate, touched only on writerQueue: open from the moment the writer session
    // exists until stopRecording closes it, so no sample can reach an input outside that span.
    static var canAppend = false
    // Seal on the whole writer lifecycle, touched only on writerQueue. stopRecording sets it
    // and record() lifts it for the next recording, so a capture callback that arrives after
    // the stop barrier cannot start a session or reopen the gate on a writer being finalized.
    static var writerSealed = true
    static let maxPermissionRetries = 3
    private static var permissionAlertShown = false
    static var startTime: Date?
    static var timePassed: TimeInterval = 0
    static var stream: SCStream!
    static var screen: SCDisplay?
    static var window: [SCWindow]?
    static var application: [SCRunningApplication]?
    static var streamType: StreamType?
    static var availableContent: SCShareableContent?
    static let excludedApps = ["", "com.apple.dock", "com.apple.screencaptureui", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.systemuiserver", "com.apple.WindowManager", "dev.mnpn.Azayaka", "com.gaosun.eul", "com.pointum.hazeover", "net.matthewpalmer.Vanilla", "com.dwarvesv.minimalbar", "com.bjango.istatmenus.status"]
    
    static func updateAvailableContentSync() -> SCShareableContent? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: SCShareableContent? = nil

        updateAvailableContent { content in
            result = content
            semaphore.signal()
        }

        semaphore.wait()
        return result
    }
    
    private static func updateAvailableContent(onScreenOnly: Bool = true, retriesLeft: Int = maxPermissionRetries, completion: @escaping (SCShareableContent?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: onScreenOnly) { [self] content, error in
            if let error = error {
                switch error {
                case SCStreamError.userDeclined:
                    // A grant given while the app is running only lands on a later attempt, so the
                    // caller is answered by whichever attempt settles it rather than by this one.
                    if retriesLeft > 0 {
                        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                            self.updateAvailableContent(onScreenOnly: onScreenOnly, retriesLeft: retriesLeft - 1, completion: completion)
                        }
                        return
                    }
                    requestPermissions() // a denied grant never resolves itself, so the chain has to end
                default:
                    print("Error: failed to fetch available content: ".local, error.localizedDescription)
                }
                completion(nil) // 在错误情况下返回 nil
                return
            }

            availableContent = content
            if let displays = content?.displays, !displays.isEmpty {
                completion(content) // 返回成功获取的 content
            } else {
                print("There needs to be at least one display connected!".local)
                completion(nil) // 如果没有显示器连接，则返回 nil
            }
        }
    }

    static func updateAvailableContent(completion: @escaping () -> Void) {
        updateAvailableContent(onScreenOnly: false) { content in
            guard content != nil else { return }
            completion()
        }
    }
    
    static func getSelf() -> SCRunningApplication? {
        return SCContext.availableContent!.applications.first(where: { Bundle.main.bundleIdentifier == $0.bundleIdentifier })
    }
    
    static func getSelfWindows() -> [SCWindow]? {
        return SCContext.availableContent!.windows.filter( {
            guard let title = $0.title else { return false }
            return $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
            && title != "Mouse Pointer".local
            && title != "Screen Magnifier".local
            && title != "Camera Overlayer".local
            && title != "iDevice Overlayer".local
        })
    }
    
    static func getApps(isOnScreen: Bool = true, hideSelf: Bool = true) -> [SCRunningApplication] {
        var apps = [SCRunningApplication]()
        for app in getWindows(isOnScreen: isOnScreen, hideSelf: hideSelf).map({ $0.owningApplication }) {
            if !apps.contains(app!) { apps.append(app!) }
        }
        if hideSelf && ud.bool(forKey: "hideSelf") { apps = apps.filter({$0.bundleIdentifier != Bundle.main.bundleIdentifier}) }
        return apps
    }
    
    static func getWindows(isOnScreen: Bool = true, hideSelf: Bool = true) -> [SCWindow] {
        var windows = [SCWindow]()
        windows = availableContent!.windows.filter {
            guard let app =  $0.owningApplication,
                  let title = $0.title else {//, !title.isEmpty else {
                return false
            }
            return !excludedApps.contains(app.bundleIdentifier)
            && !title.contains("Item-0")
            && title != "Window"
            && $0.frame.width > 40
            && $0.frame.height > 40
        }
        if isOnScreen { windows = windows.filter({$0.isOnScreen == true}) }
        if hideSelf && ud.bool(forKey: "hideSelf") { windows = windows.filter({$0.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier}) }
        return windows
    }
    
    static func getAppIcon(_ app: SCRunningApplication) -> NSImage? {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 69, height: 69)
            return icon
        }
        let icon = NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: "blank icon")
        icon!.size = NSSize(width: 69, height: 69)
        return icon
    }
    
    static func getScreenWithMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        let screenWithMouse = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
        return screenWithMouse
    }
    
    static func getSCDisplayWithMouse() -> SCDisplay? {
        if let displays = availableContent?.displays {
            for display in displays {
                if let currentDisplayID = getScreenWithMouse()?.displayID {
                    if display.displayID == currentDisplayID {
                        return display
                    }
                }
            }
        }
        return nil
    }
    
    static func getFilePath(capture: Bool = false) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "y-MM-dd HH.mm.ss"
        return ud.string(forKey: "saveDirectory")! + (capture ? "/Capturing at ".local : "/Recording at ".local) + dateFormatter.string(from: Date())
    }
    
    // AAC and Opus reject rates outside this set, and a microphone can report 96 kHz or more.
    // ALAC and FLAC carry high rates natively, so they keep the hardware rate.
    private static func encodableSampleRate(_ rate: Int, format: String) -> Int {
        if format == AudioFormat.alac.rawValue || format == AudioFormat.flac.rawValue { return rate }
        let supported = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
        if supported.contains(rate) { return rate }
        return supported.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 48000
    }

    static func updateAudioSettings(format: String = ud.string(forKey: "audioFormat") ?? "", rate: Int = 48000, channels: Int = 2) -> [String : Any] {
        let rate = encodableSampleRate(rate, format: format)
        var audioSettings: [String : Any] = [AVSampleRateKey : rate, AVNumberOfChannelsKey : channels] // reset audioSettings
        var bitRate = ud.integer(forKey: "audioQuality") * 1000
        if rate < 44100 { bitRate = min(64000, bitRate / 2) }
        switch format {
        case AudioFormat.mp3.rawValue: fallthrough
        case AudioFormat.aac.rawValue:
            audioSettings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            audioSettings[AVEncoderBitRateKey] = bitRate
        case AudioFormat.alac.rawValue:
            audioSettings[AVFormatIDKey] = kAudioFormatAppleLossless
            audioSettings[AVEncoderBitDepthHintKey] = 16
        case AudioFormat.flac.rawValue:
            audioSettings[AVFormatIDKey] = kAudioFormatFLAC
        case AudioFormat.opus.rawValue:
            audioSettings[AVFormatIDKey] = ud.string(forKey: "videoFormat") != VideoFormat.mp4.rawValue ? kAudioFormatOpus : kAudioFormatMPEG4AAC
            audioSettings[AVEncoderBitRateKey] =  bitRate
        default:
            print("unknown audio format while setting audio settings: ".local + (ud.string(forKey: "audioFormat") ?? "[no defaults]".local))
            audioSettings[AVFormatIDKey] = kAudioFormatMPEG4AAC // settings without a format id make AVAssetWriterInput throw
            audioSettings[AVEncoderBitRateKey] = bitRate
        }
        return audioSettings
    }
    
    static func getBackgroundColor() -> CGColor {
        guard let color = ud.string(forKey: "background") else { return CGColor.black  }
        if color == BackgroundType.wallpaper.rawValue { return CGColor.black }
        switch color {
            case "clear": backgroundColor = CGColor.clear
            case "black": backgroundColor = CGColor.black
            case "white": backgroundColor = CGColor.white
            case "gray": backgroundColor = NSColor.systemGray.cgColor
            case "yellow": backgroundColor = NSColor.systemYellow.cgColor
            case "orange": backgroundColor = NSColor.systemOrange.cgColor
            case "green": backgroundColor = NSColor.systemGreen.cgColor
            case "blue": backgroundColor = NSColor.systemBlue.cgColor
            case "red": backgroundColor = NSColor.systemRed.cgColor
            default: backgroundColor = ud.cgColor(forKey: "userColor") ?? CGColor.black
        }
        return backgroundColor
    }
    
    static func performMicCheck() async {
        guard ud.bool(forKey: "recordMic") == true else { return }
        if await AVCaptureDevice.requestAccess(for: .audio) { return }

        ud.setValue(false, forKey: "recordMic")
        DispatchQueue.main.async {
            let alert = createAlert(title: "Permission Required",
                                                       message: "QuickRecorder needs permission to record your microphone.",
                                                       button1: "Open Settings",
                                                       button2: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
        }
    }
    
    private static func requestPermissions() {
        DispatchQueue.main.async {
            // Every declined fetch funnels here, and several views can each have one in
            // flight, so the alert is shown once. Content already in hand means another
            // fetch was granted while this one was queued, and quitting would be wrong.
            guard !permissionAlertShown, availableContent == nil else { return }
            permissionAlertShown = true
            let alert = createAlert(title: "Permission Required",
                                                       message: "QuickRecorder needs screen recording permissions, even if you only intend on recording audio.",
                                                       button1: "Open Settings",
                                                       button2: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
            NSApp.terminate(self)
        }
    }
    
    static func requestCameraPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized, .restricted, .notDetermined:
            break
        case .denied:
            DispatchQueue.main.async {
                let alert = createAlert(title: "Permission Required",
                                                           message: "QuickRecorder needs this permission to record your camera or mobile device.",
                                                           button1: "Open Settings",
                                                           button2: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                }
            }
        @unknown default:
            break
        }
    }
    
    static func getWallpaper(_ display: SCDisplay) -> NSImage? {
        guard let screen = display.nsScreen else { return nil }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        do {
            var wallpaper: NSImage?
            try wallpaper = NSImage(data: Data(contentsOf: url))
            if let w = wallpaper { return w }
        } catch {
            print("load wallpaper error: \(error)")
        }
        return nil
    }
    
    static func getRecordingSize() -> String {
        do {
            let fileAttr = try fd.attributesOfItem(atPath: filePath)
            let byteFormat = ByteCountFormatter()
            byteFormat.allowedUnits = [.useMB]
            byteFormat.countStyle = .file
            return byteFormat.string(fromByteCount: fileAttr[FileAttributeKey.size] as! Int64)
        } catch {
            print(String(format: "failed to fetch file for size indicator: %@".local, error.localizedDescription))
        }
        return "Unknown".local
    }
    
    static func getRecordingLength() -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.zeroFormattingBehavior = .pad
        formatter.unitsStyle = .positional
        if isPaused { return formatter.string(from: timePassed) ?? "Unknown".local }
        timePassed = Date.now.timeIntervalSince(startTime ?? Date.now)
        return formatter.string(from: timePassed) ?? "Unknown".local
    }
    
    static func isCameraRunning() -> Bool {
        var preview = false
        var capture = false
        if let session = previewSession { preview = session.isRunning }
        if let session = captureSession { capture = session.isRunning }
        return (preview || capture)
    }
    
    static func pauseRecording() {
        isPaused.toggle()
        PopoverState.shared.isPaused = isPaused
        if !isPaused {
            isResume = true
            startTime = Date.now.addingTimeInterval(-1) - SCContext.timePassed
        }
    }
    
    static func append(_ sample: @autoclosure () -> CMSampleBuffer?, to input: AVAssetWriterInput) {
        guard canAppend, !writeFailureHandled, input.isReadyForMoreMediaData, let sample = sample() else { return }
        write(sample, to: input)
    }

    private static func write(_ sample: CMSampleBuffer, to input: AVAssetWriterInput) {
        if input.append(sample) { return }
        guard vW?.status == .failed else { return } // a rejected sample on a healthy writer is a normal drop
        abortRecording()
    }

    static func abortRecording(reason: String? = nil) {
        guard !writeFailureHandled else { return }
        DispatchQueue.main.async { // serialises the flag against the capture queues; stream is ScreenCaptureKit-only
            guard !writeFailureHandled, stream != nil else { return }
            writeFailureHandled = true
            let message = reason ?? vW?.error?.localizedDescription ?? "Unknown Error".local
            showNotification(title: "Recording Stopped".local, body: message, id: "quickrecorder.error.\(UUID().uuidString)")
            appLog.error("Aborting recording: \(message, privacy: .public)")
            stopRecording(trigger: "abort")
        }
    }

    static func mixIntermediateURL(for videoURL: URL) -> URL {
        return videoURL.deletingPathExtension()
    }

    static func mixOutputURL(for videoURL: URL) -> URL {
        return videoURL.deletingPathExtension().deletingPathExtension()
    }

    private static func hasSpaceToMix(source: URL) -> Bool {
        guard let size = DiskSpace.fileSize(at: source.path),
              let free = DiskSpace.availableBytes(at: source.path) else { return true }
        return free > size + DiskSpace.stopThreshold // mixAudioTracks writes a full copy next to the source
    }

    private static func salvageUnmixedRecording(reason: String, source: URL, preview: NSImage?) {
        let target = mixOutputURL(for: source)
        try? fd.removeItem(at: mixIntermediateURL(for: source))
        var saved = source
        if !fd.fileExists(atPath: target.path), (try? fd.moveItem(at: source, to: target)) != nil { saved = target }
        saveMP3Copy(of: saved)
        showNotification(title: "Audio Not Mixed".local,
                         body: reason + " " + String(format: "The recording was saved with separate audio tracks to: %@".local, saved.path),
                         id: "quickrecorder.error.\(UUID().uuidString)")
        DispatchQueue.main.async { showPreview(path: saved.path, image: preview) }
    }

    /// `trigger` names what asked for the stop, for the system log.
    static func stopRecording(trigger: String) {
        appLog.notice("Stopping recording (\(trigger, privacy: .public)): \(String(describing: streamType), privacy: .public), \(Int(timePassed))s")
        DiskSpace.stopMonitoring()
        if ud.bool(forKey: "preventSleep") { SleepPreventer.shared.allowSleep() }
        autoStop = 0
        lastPTS = nil
        lastMicPTS = nil
        recordCam = ""
        recordDevice = ""
        isMagnifierEnabled = false
        mousePointer.orderOut(nil)
        screenMagnifier.orderOut(nil)
        AppDelegate.shared.stopGlobalMouseMonitor()

        if let w = NSApp.windows.first(where:  { $0.title == "Area Overlayer".local }) { w.close() }
        
        // Closing the gate waits for any append in flight and rejects every later one,
        // so the markAsFinished and finishWriting below can never collide with a sample.
        writerQueue.sync { canAppend = false; writerSealed = true }
        if stream != nil { stream.stopCapture() }
        stream = nil
        if ud.bool(forKey: "recordMic") {
            // Sources stop before the input is finished: a mic buffer still in flight
            // would otherwise append to a finished input, which throws.
            AudioRecorder.shared.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            //DispatchQueue.global().async { try? audioEngine.inputNode.setVoiceProcessingEnabled(false) }
            if ud.bool(forKey: "enableAEC") { try? AECEngine.stopAudioUnit() }
            micInput.markAsFinished()
        }
        let audioCaptureEmpty  = (streamType == .systemaudio && startTime == nil)
        let audioCaptureFailed = (streamType == .systemaudio && audioWriteFailed)
        if streamType != .systemaudio {
            if vW == nil || startTime == nil {
                // No frame ever arrived, so the writer session never started and finalising it
                // would leave a 0 KB file behind.
                vW?.cancelWriting()
                try? fd.removeItem(atPath: filePath)
                showNotification(title: "Recording Not Saved".local, body: "No video was captured, so nothing was saved. Try recording again.".local, id: "quickrecorder.error.\(UUID().uuidString)")
            } else {
                let dispatchGroup = DispatchGroup()
                dispatchGroup.enter()
                vwInput.markAsFinished()
                if #available(macOS 13, *) { awInput.markAsFinished() }
                vW.finishWriting {
                    defer { dispatchGroup.leave() }
                    if vW.status != .completed {
                        appLog.error("Writing the recording failed: status \(vW.status.rawValue), \(vW.error?.localizedDescription ?? "no error", privacy: .public)")
                        let err = vW.error?.localizedDescription ?? "Unknow Error"
                        if !writeFailureHandled { showNotification(title: "Failed to save file".local, body: "\(err)", id: "quickrecorder.error.\(UUID().uuidString)") }
                    } else {
                        appLog.notice("Recording written: \(filePath.url.lastPathComponent, privacy: .public)")
                        if ud.bool(forKey: "recordMic") && ud.bool(forKey: "recordWinSound") && ud.bool(forKey: "remuxAudio") {
                            // The mix outlives this recording, so it works from values taken now:
                            // starting another recording rewrites filePath and clears firstFrame.
                            let source = filePath.url
                            let preview = firstFrame?.nsImage
                            guard hasSpaceToMix(source: source) else {
                                salvageUnmixedRecording(reason: "Not enough free disk space to mix the audio tracks.".local, source: source, preview: preview)
                                return
                            }
                            mixAudioTracks(videoURL: source) { result in
                                switch result {
                                case .success(let url):
                                    appLog.notice("Mixed audio tracks into \(url.lastPathComponent, privacy: .public)")
                                    saveMP3Copy(of: url)
                                    if !ud.bool(forKey: "showPreview") {
                                        showNotification(title: "Recording Completed".local, body: String(format: "File saved to: %@".local, url.path), id: "quickrecorder.completed.\(UUID().uuidString)")
                                    }
                                    DispatchQueue.main.async {
                                        if ud.bool(forKey: "trimAfterRecord") {
                                            AppDelegate.shared.createNewWindow(view: VideoTrimmerView(videoURL: url), title: url.lastPathComponent, only: false)
                                        } else {
                                            showPreview(path: url.path, image: preview)
                                        }
                                    }
                                case .failure(let error):
                                    appLog.error("Mixing audio tracks failed: \(error.localizedDescription, privacy: .public)")
                                    salvageUnmixedRecording(reason: error.localizedDescription, source: source, preview: preview)
                                }
                            }
                        }
                    }
                }
                dispatchGroup.wait()
            }
        } else {
            if ud.bool(forKey: "recordMic") {
                if audioCaptureEmpty { vW?.cancelWriting() } else { vW.finishWriting {} }
            }
        }
        
        DispatchQueue.main.async {
            controlPanel.close()
            if isCameraRunning() {
                if camWindow.isVisible { camWindow.close() }
                if deviceWindow.isVisible { deviceWindow.close() }
                if let preview = previewSession { preview.stopRunning() }
                if let capture = captureSession { capture.stopRunning() }
            }
        }
        
        audioFile = nil // close audio file
        audioFile2 = nil // close audio file2
        if streamType == .systemaudio && !audioCaptureFailed { // a failed write is reported by abortRecording, and whatever was written stays on disk
            if audioCaptureEmpty {
                try? fd.removeItem(atPath: filePath)
                showNotification(title: "Recording Not Saved".local, body: "No audio was captured, so nothing was saved. Try recording again.".local, id: "quickrecorder.error.\(UUID().uuidString)")
            } else if ud.string(forKey: "audioFormat") == AudioFormat.mp3.rawValue && !ud.bool(forKey: "recordMic") {
                Task {
                    let outPutUrl = (String(filePath.dropLast(4)) + ".mp3").url
                    do {
                        try await m4a2mp3(inputUrl: filePath1.url, outputUrl: outPutUrl)
                        try? fd.removeItem(atPath: filePath1)
                        if !ud.bool(forKey: "showPreview") {
                            let title = "Recording Completed".local
                            let body = String(format: "File saved to: %@".local, outPutUrl.path.removingPercentEncoding!)
                            let id = "quickrecorder.completed.\(UUID().uuidString)"
                            showNotification(title: title, body: body, id: id)
                        } else {
                            DispatchQueue.main.async { showPreview(path: outPutUrl.path, image: NSImage(named: "audioIcon")) }
                        }
                    } catch {
                        showNotification(title: "Failed to save file".local, body: "\(error.localizedDescription)", id: "quickrecorder.error.\(UUID().uuidString)")
                    }
                }
            } else {
                if ud.bool(forKey: "remuxAudio") && ud.bool(forKey: "recordMic") {
                    let fileURL = filePath.url
                    let document = try? qmaPackageHandle.load(from: fileURL)
                    if let document = document {
                        let audioPlayerManager = AudioPlayerManager()
                        audioPlayerManager.loadAudioFiles(format: document.info.format, package: fileURL, encoder: document.info.encoder, saveMP3: document.info.exportMP3)
                        audioPlayerManager.sysVol = document.info.sysVol
                        audioPlayerManager.micVol = document.info.micVol
                        let exportMP3 = document.info.exportMP3
                        let format = exportMP3 ? "mp3" : document.info.format
                        let saveURL = fileURL.deletingPathExtension().appendingPathExtension(format)
                        audioPlayerManager.saveFile(saveURL, saveAsMP3: exportMP3)
                    }
                } else {
                    if !ud.bool(forKey: "showPreview") {
                        let title = "Recording Completed".local
                        let body = String(format: "File saved to: %@".local, filePath)
                        let id = "quickrecorder.completed.\(UUID().uuidString)"
                        showNotification(title: title, body: body, id: id)
                    } else {
                        showPreview(path: filePath, image: NSImage(named: "qmaIcon"))
                    }
                }
            }
        }
        
        isPaused = false
        hideMousePointer = false
        window = nil
        screen = nil
        startTime = nil
        AppDelegate.shared.presenterType = "OFF"
        updateStatusBar()
        
        if !(ud.bool(forKey: "recordMic") && ud.bool(forKey: "recordWinSound") && ud.bool(forKey: "remuxAudio")) && streamType != .systemaudio {
            if vW?.status != .completed {
                streamType = nil
                return
            }
            if !ud.bool(forKey: "showPreview") {
                let title = "Recording Completed".local
                let body = String(format: "File saved to: %@".local, filePath)
                let id = "quickrecorder.completed.\(UUID().uuidString)"
                showNotification(title: title, body: body, id: id)
            } else {
                showPreview(path: filePath, image: firstFrame?.nsImage)
            }
            saveMP3Copy(of: filePath.url)
            trimVideo()
        }
        
        streamType = nil
        firstFrame = nil
    }
    
    // The frame comes from the caller: by the time an asynchronous export reports back,
    // firstFrame belongs to whichever recording started since.
    static func showPreview(path: String, image: NSImage?) {
        if !ud.bool(forKey: "showPreview") { return }
        if let previewImage = image, let screen = getScreenWithMouse() {
            let contentView = NSHostingView(rootView: PreviewView(frame: previewImage, filePath: path))
            previewWindow.contentView = contentView
            previewWindow.setFrameOrigin(NSPoint(x: screen.frame.maxX - 280, y: screen.frame.minY + 20))
            previewWindow.orderFront(self)
        }
    }
    
    static func m4a2mp3(inputUrl: URL, outputUrl: URL) async throws {
        let progress = Progress()
        let lameEncoder = try SwiftLameEncoder(
            sourceUrl: inputUrl,
            configuration: .init(
                sampleRate: .custom(48000),
                bitrateMode: .constant(Int32(ud.integer(forKey: "audioQuality"))),
                quality: .nearBest
            ),
            destinationUrl: outputUrl,
            progress: progress // optional
        )
        try await lameEncoder.encode(priority: .userInitiated)
    }
    
    // What a player plays by default, the enabled audio tracks, saved as an MP3 beside the video
    // when the user asked for one.
    static func saveMP3Copy(of videoURL: URL) {
        guard ud.bool(forKey: "saveMP3") else { return }
        Task.detached(priority: .utility) {
            let mp3URL = videoURL.deletingPathExtension().appendingPathExtension("mp3")
            // The encoder appends to an existing file, and the failure path deletes what it wrote.
            guard !fd.fileExists(atPath: mp3URL.path) else { return }
            let m4aURL = fd.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
            defer { try? fd.removeItem(at: m4aURL) }
            do {
                guard let exportSession = try await playedAudioExport(of: AVAsset(url: videoURL)) else { return }
                exportSession.outputURL = m4aURL
                exportSession.outputFileType = .m4a
                await exportSession.export()
                if let error = exportSession.error { throw error }
                try await m4a2mp3(inputUrl: m4aURL, outputUrl: mp3URL)
            } catch {
                try? fd.removeItem(at: mp3URL)
                print("Failed to save MP3: \(error.localizedDescription)")
                showNotification(title: "Failed to save MP3".local, body: error.localizedDescription, id: "quickrecorder.error.\(UUID().uuidString)")
            }
        }
    }

    // Export of a video's enabled audio tracks to an .m4a, or nil when it has none. A lone AAC or
    // ALAC track fits an .m4a as it is; anything else is encoded to AAC, which also sums several
    // tracks into one.
    private static func playedAudioExport(of asset: AVAsset) async throws -> AVAssetExportSession? {
        var tracks = [AVAssetTrack]()
        for track in try await asset.loadTracks(withMediaType: .audio) where try await track.load(.isEnabled) {
            tracks.append(track)
        }
        guard !tracks.isEmpty else { return nil }
        let range = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let composition = AVMutableComposition()
        for track in tracks {
            try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(range, of: track, at: .zero)
        }
        let formats = tracks.count == 1 ? try await tracks[0].load(.formatDescriptions) : []
        let copyable = formats.count == 1 && [kAudioFormatMPEG4AAC, kAudioFormatAppleLossless].contains(CMFormatDescriptionGetMediaSubType(formats[0]))
        return AVAssetExportSession(asset: composition, presetName: copyable ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleM4A)
    }

    static func trimVideo() {
        if ud.bool(forKey: "trimAfterRecord") {
            let fileURL = filePath.url
            AppDelegate.shared.createNewWindow(view: VideoTrimmerView(videoURL: fileURL), title: fileURL.lastPathComponent, only: false)
        }
    }
    
    static func getCameras() -> [AVCaptureDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .externalUnknown], mediaType: .video, position: .unspecified)
        return discoverySession.devices
    }
    
    static func getMicrophone() -> [AVCaptureDevice] {
        var discoverySession: AVCaptureDevice.DiscoverySession
        if #available(macOS 15.0, *) {
            discoverySession = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInMicrophone, .microphone], mediaType: .audio, position: .unspecified)
        } else {
            discoverySession = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInMicrophone, .externalUnknown], mediaType: .audio, position: .unspecified)
        }
        return discoverySession.devices.filter({ !$0.localizedName.contains("CADefaultDeviceAggregate") })
    }
    
    static func getiDevice() -> [AVCaptureDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(deviceTypes: [.externalUnknown], mediaType: .muxed, position: .unspecified)
        return discoverySession.devices
    }
    
    static func getCurrentMic() -> AVCaptureDevice? {
        let deviceName = ud.string(forKey: "micDevice")
        return getMicrophone().first(where: { $0.localizedName == deviceName })
    }
    
    // Channels the microphone actually delivers. Built-in mics are mono, and declaring a
    // stereo track for them costs 3 dB: the encoder spreads the one channel across two.
    static func getMicChannelCount() -> Int {
        guard let device = getCurrentMic(),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee
        else { return 2 }
        return max(1, min(2, Int(asbd.mChannelsPerFrame)))
    }

    /*static func getDefaultChannelCount() -> Int? {
        var deviceID = AudioObjectID(0)
        var propertySize = UInt32(MemoryLayout.size(ofValue: deviceID))
        
        // 获取默认音频输入设备
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propertySize,
            &deviceID
        )
        
        guard status == noErr else {
            print("Failed to get default audio input device")
            return nil
        }
        
        // 获取通道数
        address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        // 查询流配置信息
        var streamConfig: UnsafeMutableAudioBufferListPointer?
        propertySize = 0
        
        // 先获取属性大小
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &propertySize)
        guard sizeStatus == noErr else {
            print("Failed to get size for stream configuration")
            return nil
        }
        
        // 分配内存以存储音频流配置
        let bufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(propertySize))
        defer { bufferList.deallocate() }
        
        let configStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &propertySize, bufferList)
        guard configStatus == noErr else {
            print("Failed to get stream configuration")
            return nil
        }
        
        streamConfig = UnsafeMutableAudioBufferListPointer(bufferList)
        
        // 计算通道总数
        var totalChannels = 0
        for buffer in streamConfig! {
            totalChannels += Int(buffer.mNumberChannels)
        }
        return max(2, totalChannels)
    }*/
    
    static func getSampleRate() -> Int? {
        if let device = getCurrentMic() {
            let activeFormat = device.activeFormat
            let description = activeFormat.formatDescription
            
            if let audioStreamBasicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                let sampleRate = audioStreamBasicDescription.mSampleRate
                return Int(sampleRate)
            }
        }
        return getDefaultSampleRate()
    }
    
    static func getDefaultSampleRate() -> Int? {
        var deviceID = AudioObjectID(0)
        var propertySize = UInt32(MemoryLayout.size(ofValue: deviceID))
        
        // 获取默认音频输入设备
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propertySize,
            &deviceID
        )
        
        guard status == noErr else {
            print("Failed to get default audio input device")
            return nil
        }
        
        // 获取采样率
        var sampleRate: Double = 0
        propertySize = UInt32(MemoryLayout.size(ofValue: sampleRate))
        
        address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let sampleRateStatus = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &propertySize,
            &sampleRate
        )
        
        guard sampleRateStatus == noErr else {
            print("Failed to get sample rate for the default input device")
            return nil
        }
        
        return Int(sampleRate)
    }
    
    static func adjustTime(sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        guard CMSampleBufferGetFormatDescription(sample) != nil else { return nil }
        
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timingInfo = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: nil)

        for i in 0..<timingInfo.count {
            if timingInfo[i].decodeTimeStamp.flags.contains(.valid) {
                timingInfo[i].decodeTimeStamp = CMTimeSubtract(timingInfo[i].decodeTimeStamp, offset)
            }
            if timingInfo[i].presentationTimeStamp.flags.contains(.valid) {
                timingInfo[i].presentationTimeStamp = CMTimeSubtract(timingInfo[i].presentationTimeStamp, offset)
            }
        }
        
        var outSampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: timingInfo.count, sampleTimingArray: &timingInfo, sampleBufferOut: &outSampleBuffer)

        return outSampleBuffer
    }

    static func offsetSample(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        guard timeOffset.value > 0 else { return sampleBuffer }
        return adjustTime(sample: sampleBuffer, by: timeOffset) ?? sampleBuffer
    }

    static func appendMic(_ sample: @autoclosure () -> CMSampleBuffer?) {
        // Mic sources deliver on their own queues; the cheap check outside the queue drops
        // the steady stream of buffers that arrive while no session exists yet.
        guard !writeFailureHandled, startTime != nil, let sample = sample() else { return }
        writerQueue.sync {
            guard canAppend, vW?.status == .writing, micInput.isReadyForMoreMediaData else { return }
            let buffer = offsetSample(sample)
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            // Drop any backward-PTS buffer that slips through the resume window: mic runs on its
            // own queue and can append before the resume block refreshes timeOffset, and a
            // non-monotonic append would fail the whole shared writer. One guard var suffices
            // because a single mic source is active per recording.
            if let last = lastMicPTS, CMTimeCompare(pts, last) <= 0 { return }
            lastMicPTS = pts
            write(buffer, to: micInput)
        }
    }

    static func showNotification(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = UNNotificationSound.default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { print("Notification failed to send：\(error.localizedDescription)") }
        }
    }
    
    static func mixAudioTracks(videoURL: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        showNotification(title: "Still Processing".local, body: "Mixing audio track...".local, id: "quickrecorder.processing.\(UUID().uuidString)")
        // Levelling decodes both tracks end to end, and stopRecording blocks on the writer
        // completion this is called from, so measuring here would freeze the UI for that long.
        DispatchQueue.global(qos: .userInitiated).async { performAudioMix(videoURL: videoURL, completion: completion) }
    }

    private static func performAudioMix(videoURL: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let asset = AVAsset(url: videoURL)
        let audioOutputURL = mixIntermediateURL(for: videoURL)
        let outputURL = mixOutputURL(for: videoURL)
        let audioOnlyComposition = AVMutableComposition()
        
        let fileEnding = ud.string(forKey: "videoFormat") ?? ""
        var fileType: AVFileType?
        switch fileEnding {
        case VideoFormat.mov.rawValue: fileType = AVFileType.mov
        case VideoFormat.mp4.rawValue: fileType = AVFileType.mp4
        default: assertionFailure("loaded unknown video format".local)
        }
        
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard audioTracks.count > 1 else {
            completion(.failure(NSError(domain: "AudioTrackError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not enough audio tracks found."])))
            return
        }
        
        for audioTrack in audioTracks {
            if let compositionAudioTrack = audioOnlyComposition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                do {
                    try compositionAudioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: audioTrack, at: .zero)
                } catch {
                    completion(.failure(NSError(domain: "AudioTrackInsertionError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to insert audio track: \(error.localizedDescription)"])))
                    return
                }
            }
        }
        
        // Parameters must name the composition's own tracks: the source asset numbers its
        // tracks differently, and a parameter whose trackID matches nothing is dropped.
        let audioMix = AVMutableAudioMix()
        let mixTracks = audioOnlyComposition.tracks(withMediaType: .audio)
        audioMix.inputParameters = zip(mixTracks, audioTracks).map { mixTrack, sourceTrack in
            let parameters = AVMutableAudioMixInputParameters(track: mixTrack)
            parameters.trackID = mixTrack.trackID
            parameters.setVolume(AudioLevel.matchVolume(for: sourceTrack, in: asset), at: .zero)
            return parameters
        }

        guard let audioExportSession = AVAssetExportSession(asset: audioOnlyComposition, presetName: AVAssetExportPresetHighestQuality) else {
            completion(.failure(NSError(domain: "AudioExportSessionError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create audio export session."])))
            return
        }
        audioExportSession.outputURL = audioOutputURL
        audioExportSession.outputFileType = fileType ?? .mp4
        audioExportSession.audioMix = audioMix
        
        audioExportSession.exportAsynchronously {
            /*var exportStatus: AVAssetExportSession.Status = .unknown
            
            // Loop until export session is completed, failed, or cancelled
            while exportStatus != .completed && exportStatus != .failed && exportStatus != .cancelled {
                exportStatus = audioExportSession.status
                Thread.sleep(forTimeInterval: 0.1)
            }*/
            
            switch audioExportSession.status {
            case .completed:
                let mixAsset = AVAsset(url: audioOutputURL)
                guard let videoTrack = asset.tracks(withMediaType: .video).first,
                      let mixTrack = mixAsset.tracks(withMediaType: .audio).first else {
                    completion(.failure(NSError(domain: "AudioTrackError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to get the mixed audio or video track."])))
                    return
                }
                // The mix plays by default; the tracks as recorded ride along for a player to
                // switch to. initVideo adds system audio before the microphone.
                let audio = [TrackMuxer.AudioTrack(track: mixTrack, asset: mixAsset, title: "Mixed Audio".local),
                             TrackMuxer.AudioTrack(track: audioTracks[0], asset: asset, title: "System Output".local),
                             TrackMuxer.AudioTrack(track: audioTracks[1], asset: asset, title: "Microphone Input".local)]
                TrackMuxer.write(video: videoTrack, in: asset, audio: audio, to: outputURL, fileType: fileType ?? .mp4) { error in
                    if let error = error { return completion(.failure(error)) }
                    try? fd.removeItem(at: videoURL)
                    try? fd.removeItem(at: audioOutputURL)
                    completion(.success(outputURL))
                }
            case .failed:
                completion(.failure(audioExportSession.error ?? NSError(domain: "ExportError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Export failed for an unknown reason."])))
            case .cancelled:
                completion(.failure(NSError(domain: "ExportCancelled", code: -1, userInfo: [NSLocalizedDescriptionKey: "Export was cancelled."])))
            default:
                break
            }
        }
    }
}
