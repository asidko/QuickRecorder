//
//  StatusBarItem.swift
//  QuickRecorder
//
//  Created by apple on 2024/4/16.
//

import SwiftUI
import os

class PopoverState: ObservableObject {
    static let shared = PopoverState()
    @Published var isShowing: Bool = false
    @Published var isPaused: Bool = false
}

// MARK: - Click routing
// On macOS 27 a status item click may arrive only as the button's action, never reaching the SwiftUI
// controls inside it, so every click goes to the button, which runs the control under the pointer.

private let statusItemSpace = "QuickRecorder.statusItem"

/// Hosts the status item's content without taking clicks, so they reach the status bar button.
final class StatusItemHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A clickable control in the status item: its frame in the hosting view and what a click on it does.
struct StatusItemControl: Equatable {
    let frame: CGRect
    let action: () -> Void
    // A control's action never changes, so the frames alone tell whether the layout did.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.frame == rhs.frame }
}

struct StatusItemControlsKey: PreferenceKey {
    static let defaultValue: [StatusItemControl] = []
    static func reduce(value: inout [StatusItemControl], nextValue: () -> [StatusItemControl]) { value += nextValue() }
}

/// The controls laid out in the status item right now, kept current by the view `updateStatusBar()` installs.
var statusItemControls: [StatusItemControl] = []

/// A plain button whose action also runs when the menu bar routes a click on it through the status item.
struct StatusItemButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action, label: label)
            .buttonStyle(.plain)
            .background(GeometryReader { geometry in
                Color.clear.preference(key: StatusItemControlsKey.self,
                                       value: [StatusItemControl(frame: geometry.frame(in: .named(statusItemSpace)), action: action)])
            })
    }
}

func stopActiveRecording(trigger: String) {
    if SCContext.streamType == .idevice {
        appLog.notice("Stopping iDevice recording (\(trigger, privacy: .public))")
        AVOutputClass.shared.stopRecording()
    } else {
        SCContext.stopRecording(trigger: trigger)
    }
}

extension AppDelegate {
    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        if SCContext.streamType == nil {
            PopoverState.shared.isShowing = true
            return
        }
        let type = NSApp.currentEvent?.type
        let secondary = type == .rightMouseDown || type == .rightMouseUp || NSEvent.modifierFlags.contains(.control)
        let control = secondary ? nil : statusItemControl(under: sender)
        appLog.notice("Status item clicked (event type \(type.map { Int($0.rawValue) } ?? -1)): \(control.map { "control at x \(Int($0.frame.minX))" } ?? "menu", privacy: .public)")
        if let control {
            control.action()
        } else {
            showRecordingMenu(from: sender)
        }
    }

    /// The control under the pointer, read directly because on macOS 27 the click's event always sits
    /// at the item's centre. A pointer below the item means a keyboard-driven click, which has none.
    private func statusItemControl(under button: NSStatusBarButton) -> StatusItemControl? {
        guard let window = button.window, let content = button.subviews.first else { return nil }
        let pointer = NSEvent.mouseLocation
        guard pointer.y >= window.frame.minY else { return nil }
        let x = content.convert(window.convertPoint(fromScreen: pointer), from: nil).x // controls sit in one row
        return statusItemControls.first { $0.frame.minX <= x && x < $0.frame.maxX }
    }

    private func showRecordingMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Stop Recording".local, action: #selector(stopRecordingFromMenu), keyEquivalent: "").target = self
        if SCContext.streamType != .idevice {
            let title = SCContext.isPaused ? "Resume Recording" : "Pause Recording"
            menu.addItem(withTitle: title.local, action: #selector(pauseRecordingFromMenu), keyEquivalent: "").target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
    }

    @objc private func stopRecordingFromMenu() { stopActiveRecording(trigger: "status item menu") }
    @objc private func pauseRecordingFromMenu() { SCContext.pauseRecording() }
}

struct StatusBarItem: View {
    @State private var deviceWindowIsShowing = true
    @State private var isMainMenuShowing = false
    @State private var isHovering = false
    @State private var recordingLength = "00:00"
    //@State private var isPassed = SCContext.isPaused
    @StateObject private var popoverState = PopoverState.shared
    //@NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @AppStorage("miniStatusBar") private var miniStatusBar: Bool = false
    //@AppStorage("highlightMouse") private var highlightMouse: Bool = false
    private var appDelegate = AppDelegate.shared
    
    var body: some View {
        HStack(spacing: 0) {
            if SCContext.streamType != nil {
                ZStack {
                    Rectangle()
                        .fill(Color.mypurple)
                        .shadow(color: .black.opacity(0.3), radius: 4)
                        .cornerRadius(4)
                    HStack(spacing: 4) {
                        if miniStatusBar {
                            if isHovering {
                                StatusItemButton(action: { stopActiveRecording(trigger: "stop button") }) {
                                    ZStack {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.red)
                                            .frame(width: 10, alignment: .center)
                                        Image(systemName: "stop.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                    }
                                }
                                if SCContext.streamType != .idevice {
                                    StatusItemButton(action: SCContext.pauseRecording) {
                                        Image(systemName: popoverState.isPaused ? "play.circle.fill" : "pause.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                    }
                                } else {
                                    StatusItemButton(action: toggleDeviceWindow) {
                                        Image(systemName: "eye.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                            .opacity(deviceWindowIsShowing ? 1 : 0.7)
                                    }
                                }
                                if SCContext.streamType != .systemaudio && SCContext.streamType != .idevice && SCContext.streamType != .window {
                                    StatusItemButton(action: showCameraPopover) {
                                        Image(systemName: "camera.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                    }
                                }
                            } else {
                                Text(recordingLength)
                                    .foregroundStyle(.white)
                                    .font(.system(size: 15).monospaced())
                                    .offset(x: 0.5)
                            }
                        } else {
                            Group {
                                StatusItemButton(action: { stopActiveRecording(trigger: "stop button") }) {
                                    ZStack {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.red)
                                            .frame(width: 10, alignment: .center)
                                        Image(systemName: "stop.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                    }
                                }
                                if SCContext.streamType != .idevice {//&& SCContext.streamType != .systemaudio {
                                    StatusItemButton(action: SCContext.pauseRecording) {
                                        Image(systemName: popoverState.isPaused ? "play.circle.fill" : "pause.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white)
                                            .frame(width: 16, alignment: .center)
                                    }
                                }
                                Text(recordingLength)
                                    .foregroundStyle(.white)
                                    .font(.system(size: 15).monospaced())
                                    .offset(x: 0.5)
                            }
                        }
                    }
                }
                .padding([.leading,.trailing], 4)
                .popover(isPresented: $popoverState.isShowing, arrowEdge: .bottom) {
                    CameraPopoverView(closePopover: { popoverState.isShowing = false })
                }
                .onReceive(updateTimer) { t in
                    recordingLength = SCContext.getRecordingLength()
                    let timePassed = Date.now.timeIntervalSince(SCContext.startTime ?? t)
                    if SCContext.autoStop != 0 && timePassed / 60 >= CGFloat(SCContext.autoStop) { SCContext.stopRecording(trigger: "auto-stop timer") }
                    if let visible = statusBarItem.button?.window?.occlusionState.contains(.visible) {
                        if visible { NSApp.windows.first(where: { $0.title == "Recording Controller".local })?.close(); return }
                        if SCContext.streamType != nil  && !visible && !(NSApp.windows.first(where: { $0.title == "Recording Controller".local })?.isVisible ?? false) {
                            guard let screen = SCContext.getScreenWithMouse() else { return }
                            let width = getStatusBarWidth()
                            let wX = (screen.frame.width - width) / 2
                            let contentView = NSHostingView(rootView: StatusBarItem())
                            contentView.frame = NSRect(x: wX, y: screen.visibleFrame.maxY, width: width, height: 24)
                            controlPanel.setFrame(contentView.frame, display: true)
                            controlPanel.contentView = contentView
                            controlPanel.makeKeyAndOrderFront(nil)
                        }
                    }
                }
                if !miniStatusBar {
                    if SCContext.streamType != .systemaudio {
                        if SCContext.streamType != .idevice {
                            StatusItemButton(action: showCameraPopover) {
                                ZStack {
                                    Rectangle()
                                        .fill(SCContext.isCameraRunning() ? Color.mygreen : .gray)
                                        .shadow(color: .black.opacity(0.3), radius: 4)
                                        .cornerRadius(4)
                                    Image("camera")
                                        .foregroundStyle(.white)
                                }.frame(width: 36).padding([.leading,.trailing], 4)
                            }
                        } else {
                            StatusItemButton(action: toggleDeviceWindow) {
                                ZStack {
                                    Rectangle()
                                        .fill(deviceWindow.isVisible ? Color.myblue : .gray.opacity(0.7))
                                        .shadow(color: .black.opacity(0.3), radius: 4)
                                        .cornerRadius(4)
                                    Image(systemName: "apps.ipad")
                                        .font(.system(size: 16))
                                        .foregroundStyle(.white)
                                }.frame(width: 36).padding([.leading,.trailing], 4)
                            }
                        }
                    }
                }
            } else if ud.bool(forKey: "showMenubar") {
                ZStack { // a click opens the popover through AppDelegate.statusItemClicked(_:)
                    Color.white.opacity(0.0001)
                    Image(systemName: "dot.circle.and.hand.point.up.left.fill")
                        .font(.system(size: 14, weight: .medium))
                        .offset(y: 1)
                }
                .popover(isPresented: $popoverState.isShowing, arrowEdge: .bottom) {
                    if #available(macOS 13, *) {
                        ContentViewNew().onAppear{ closeAllWindow() }
                    } else {
                        ContentView(fromStatusBar: true)
                            .onAppear{
                                closeAllWindow()
                                if isMacOS12 { NSApp.activate(ignoringOtherApps: true) }
                            }
                    }
                }
            }
        }
        .onTapGesture {}
        .onHover { hovering in
            isHovering = hovering
            hideMousePointer = hovering
            hideScreenMagnifier = hovering
        }
    }

    private func showCameraPopover() { popoverState.isShowing = true }

    private func toggleDeviceWindow() {
        DispatchQueue.main.async {
            if deviceWindow.isVisible { deviceWindow.close() } else { deviceWindow.orderFront(nil) }
            deviceWindowIsShowing = deviceWindow.isVisible
        }
    }
}

func updateStatusBar() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        if SCContext.streamType == nil && !ud.bool(forKey: "showMenubar") {
            statusBarItem.isVisible = false
            return
        }
        guard let button = statusBarItem.button else { return }
        //let width = SCContext.streamType == nil ? 36 : ((SCContext.streamType == .idevice || SCContext.streamType == .systemaudio) ? 138 : 158)
        let content = StatusBarItem()
            .padding(.top, isMacOS14 ? -2 : -1)
            .frame(maxWidth: .infinity, maxHeight: .infinity) // the space below then starts at the hosting view's origin
            .coordinateSpace(name: statusItemSpace)
            .onPreferenceChange(StatusItemControlsKey.self) { statusItemControls = $0 }
        let iconView = StatusItemHostingView(rootView: content)
        iconView.frame = NSRect(x: 0, y: 1, width: getStatusBarWidth(), height: isMacOS14 ? 22 : 21)
        button.subviews = [iconView]
        button.frame = iconView.frame
        button.setAccessibilityLabel("QuickRecorder")
        statusBarItem.isVisible = true
    }
}
