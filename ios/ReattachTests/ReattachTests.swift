//
//  ReattachTests.swift
//  ReattachTests
//

import Foundation
import Testing
import UIKit
import SwiftUI
import XCTest
@testable import Reattach
import ReattachNoise

@MainActor
@Suite(.serialized)
struct ReattachTests {

    @Test func permissionInboxOnlyOpensForNewUnblockedRequests() {
        var policy = PermissionInboxAutoPresentation()
        let first = PermissionAttention(target: "work:0.0", tool: "Codex", receivedAt: 1)
        let second = PermissionAttention(target: first.target, tool: first.tool, receivedAt: 2)
        let presentationResult0 = policy.update(entries: [first], serverID: "A", enabled: false, visible: false, blocked: false)
        #expect(presentationResult0 == false)
        let presentationResult1 = policy.update(entries: [first], serverID: "A", enabled: true, visible: false, blocked: false)
        #expect(presentationResult1 == false)
        let presentationResult2 = policy.update(entries: [second], serverID: "A", enabled: true, visible: false, blocked: true)
        #expect(presentationResult2 == false)
        let presentationResult3 = policy.update(entries: [second], serverID: "A", enabled: true, visible: false, blocked: false)
        #expect(presentationResult3 == true)
        let presentationResult4 = policy.update(entries: [second], serverID: "A", enabled: true, visible: false, blocked: false)
        #expect(presentationResult4 == false)
        let presentationResult5 = policy.update(entries: [first, second], serverID: "A", enabled: true, visible: true, blocked: true)
        #expect(presentationResult5 == false)
        let presentationResult6 = policy.update(entries: [first, second], serverID: "A", enabled: true, visible: false, blocked: false)
        #expect(presentationResult6 == false)
        let presentationResult7 = policy.update(entries: [first], serverID: "B", enabled: true, visible: false, blocked: false)
        #expect(presentationResult7 == true)
        let presentationResult8 = policy.update(entries: [first, second], serverID: "A", enabled: true, visible: false, blocked: false)
        #expect(presentationResult8 == false)
    }

    @Test func literalTmuxBorderStylesAndIndicators() throws {
        let style = try #require(PaneBorderStyle.parse("fg=#123456,bg=colour220"))
        #expect(style.foreground == PaneBorderStyle.parseColor("#123456"))
        #expect(style.background == TerminalTextRenderer.palette(220))
        #expect(PaneBorderStyle.parse("fg=green,bg=black")?.foreground == TerminalTextRenderer.palette(2))
        #expect(PaneBorderStyle.parse("fg=default,bg=default")?.foreground == nil)
        #expect(PaneBorderStyle.parse("fg=red,default")?.foreground == nil)
        for value in ["fg=#{?pane_active,red,blue}", "fg=colour256", "fg=#xyzxyz", "fg=red,reverse", ""] {
            #expect(PaneBorderStyle.parse(value) == nil)
        }
        let demo = ReattachAPI.demoSessions[0].windows[0]
        var window = Window(index: 0, name: "test", active: true, panes: Array(demo.panes.prefix(2)))
        #expect(PaneBorderStyle.usesHalfBorder(window))
        for (indicators, half) in [("colour", true), ("both", true), ("off", false), ("arrows", false)] {
            window.borders = PaneBorders(style: "default", activeStyle: "default", indicators: indicators)
            #expect(PaneBorderStyle.usesHalfBorder(window) == half)
        }
        #expect(!PaneBorderStyle.usesHalfBorder(demo))
        let data = Data(#"{"index":0,"name":"test","active":true,"panes":[],"borders":{"style":"fg=green","active_style":"fg=white,bg=yellow","indicators":"colour"}}"#.utf8)
        #expect(try JSONDecoder().decode(Window.self, from: data).borders?.activeStyle == "fg=white,bg=yellow")
    }

    @Test func splitViewportKeepsContentVisibleAboveTrailingBlankRows() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
        let text = UITextView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200))
        text.attributedText = TerminalTextRenderer.render("prompt $" + String(repeating: "\n", count: 100))
        text.isScrollEnabled = false
        scroll.addSubview(text)
        scroll.contentSize = text.bounds.size
        let coordinator = ZoomableTextView.Coordinator()
        coordinator.updateLatestContentBottom(in: text)
        scroll.contentOffset.y = 600
        scroll.bounds.size.height = 200
        coordinator.viewportChanged(in: scroll)
        #expect(scroll.contentOffset.y == 0)
        // With output filling the pane, follow its end after viewport resizing.
        let filled = ZoomableTextView.Coordinator()
        filled.scrollToLatest(in: scroll)
        #expect(scroll.contentOffset.y == 1000)
        scroll.bounds.size.height = 400
        filled.viewportChanged(in: scroll)
        #expect(scroll.contentOffset.y == 800)
        filled.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 300
        filled.scrollViewDidEndDragging(scroll, willDecelerate: false)
        scroll.bounds.size.height = 500
        filled.viewportChanged(in: scroll)
        #expect(scroll.contentOffset.y == 300)
    }

    @Test func closingSelectedPaneKeepsItsWindowOpen() {
        let first = Pane(index: 0, active: false, target: "work:1.0", currentPath: "/tmp")
        let active = Pane(index: 2, active: true, target: "work:1.2", currentPath: "/tmp")
        let window = Window(index: 1, name: "remaining", active: true, panes: [first, active])
        let sessions = [Session(name: "work", attached: true, windows: [window])]
        #expect(PaneNavigationItem.reconciling(target: "work:1.1", in: sessions)?.pane == active)
        // Deleting another pane must not change the current input target.
        #expect(PaneNavigationItem.reconciling(target: first.target, in: sessions)?.pane == first)
        #expect(PaneNavigationItem.reconciling(target: "work:9.0", in: sessions) == nil)
        #expect(PaneNavigationItem.reconciling(target: "other:1.1", in: sessions) == nil)
        #expect(PaneNavigationItem.reconciling(target: active.target, in: []) == nil)
        let withoutActive = [Session(name: "work", attached: true, windows: [
            Window(index: 1, name: "remaining", active: true, panes: [first])
        ])]
        #expect(PaneNavigationItem.reconciling(target: active.target, in: withoutActive)?.pane == first)
    }

    @Test func paneScrollingIsIndependentAndPreservesPositionDuringUpdates() {
        let first = UIScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
        let second = UIScrollView(frame: first.frame)
        first.contentSize = CGSize(width: 1600, height: 1200)
        second.contentSize = first.contentSize
        let firstCoordinator = ZoomableTextView.Coordinator()
        let secondCoordinator = ZoomableTextView.Coordinator()
        firstCoordinator.scrollToLatest(in: first)
        secondCoordinator.scrollToLatest(in: second)
        firstCoordinator.scrollViewWillBeginDragging(first)
        first.contentOffset = CGPoint(x: 250, y: 400)
        firstCoordinator.scrollViewDidEndDragging(first, willDecelerate: false)
        first.contentSize.height = 1400
        firstCoordinator.scrollToLatest(in: first)
        #expect(first.contentOffset == CGPoint(x: 250, y: 400))
        #expect(second.contentOffset == CGPoint(x: 0, y: 900))
        #expect(first.zoomScale == 1)
        #expect(second.zoomScale == 1)
        firstCoordinator.scrollToLatest(in: first, force: true)
        #expect(first.contentOffset == CGPoint(x: 250, y: 1100))
    }

    @Test func windowLayoutPreservesMixedSplitsAcrossViewportSizes() throws {
        let window = ReattachAPI.demoSessions[0].windows[0]
        for size in [CGSize(width: 1410, height: 800), CGSize(width: 390, height: 600)] {
            let frames = try #require(WindowLayout.frames(for: window, in: size))
            let left = try #require(frames["myproject:0.0"])
            let top = try #require(frames["myproject:0.1"])
            let bottom = try #require(frames["myproject:0.2"])
            #expect(frames.count == 3)
            #expect(abs(left.height - size.height) < 0.001)
            #expect(left.maxX < top.minX)
            #expect(top.maxY < bottom.minY)
            #expect(abs(bottom.maxX - size.width) < 0.001)
            #expect(abs(bottom.maxY - size.height) < 0.001)
        }
    }

    @Test func windowLayoutHandlesZoomAndLegacyDaemons() throws {
        var window = ReattachAPI.demoSessions[0].windows[0]
        window.zoomed = true
        let frames = try #require(WindowLayout.frames(for: window, in: CGSize(width: 800, height: 600)))
        #expect(frames.count == 1)
        #expect(frames["myproject:0.0"] == CGRect(x: 0, y: 0, width: 800, height: 600))
        let legacy = Data(#"{"index":0,"name":"main","active":true,"panes":[{"index":0,"active":true,"target":"s:0.0","current_path":"/tmp"}]}"#.utf8)
        let decoded = try JSONDecoder().decode(Window.self, from: legacy)
        #expect(decoded.panes[0].geometry == nil)
        #expect(WindowLayout.frames(for: decoded, in: CGSize(width: 800, height: 600)) == nil)
    }

    @Test func windowLayoutRejectsOverlappingOrOutOfBoundsPanes() {
        let pane = Pane(index: 0, active: true, target: "s:0.0", currentPath: "/tmp",
                        geometry: PaneGeometry(left: 0, top: 0, width: 80, height: 24))
        var other = Pane(index: 1, active: false, target: "s:0.1", currentPath: "/tmp",
                         geometry: PaneGeometry(left: 40, top: 0, width: 40, height: 24))
        for geometry in [other.geometry!, PaneGeometry(left: -1, top: 0, width: 20, height: 24),
                         PaneGeometry(left: 81, top: 0, width: 20, height: 24)] {
            other.geometry = geometry
            let window = Window(index: 0, name: "main", active: true, panes: [pane, other], width: 80, height: 24)
            #expect(WindowLayout.frames(for: window, in: CGSize(width: 800, height: 600)) == nil)
        }
    }

    @Test func localizedResourcesIncludeBothLanguagesAndPluralForms() throws {
        for (language, copy, error, camera) in [
            ("en", "Copy tmux Selection", "Could not copy the selection.", "Camera access"),
            ("ja", "tmux の選択範囲をコピー", "コピーできませんでした", "カメラ")
        ] {
            let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            #expect(bundle.localizedString(forKey: "Copy tmux Selection", value: nil, table: nil) == copy)
            #expect(bundle.localizedString(forKey: "Could not copy the selection.", value: nil, table: nil) == error)
            #expect(bundle.localizedString(forKey: "NSCameraUsageDescription", value: nil, table: "InfoPlist").contains(camera))
            for count in [0, 1, 2] {
                let text = String(localized: "\(count) pending requests", bundle: bundle, locale: Locale(identifier: language))
                let expected = language == "ja" ? "許可待ち \(count)件" : "\(count) pending request\(count == 1 ? "" : "s")"
                #expect(text == expected)
            }
            let index: UInt32 = 2
            let pane = String(localized: "Pane \(index)", bundle: bundle)
            let window = String(localized: "Window \(index)", bundle: bundle)
            #expect(pane == (language == "ja" ? "ペイン 2" : "Pane 2"))
            #expect(window == (language == "ja" ? "ウィンドウ 2" : "Window 2"))
            let server = "日本語-server"
            let prompt = String(localized: "Are you sure you want to delete \(server)?", bundle: bundle)
            #expect(prompt == (language == "ja" ? "「日本語-server」を削除しますか？" : "Are you sure you want to delete 日本語-server?"))
        }
    }

    @Test func directInputAcquiresFocusAfterMountingAndConnection() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        let input = TerminalInputTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 48))
        input.isEditable = false
        input.requestKeyboardFocus()
        controller.view.addSubview(input)
        window.makeKeyAndVisible()
        defer {
            input.resignFirstResponder()
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!input.isFirstResponder)
        input.isEditable = true
        input.requestKeyboardFocus()
        for _ in 0..<100 {
            if input.isFirstResponder { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(input.isFirstResponder)
        // Display replacement must not remove the separate keyboard responder.
        let display = UIView()
        controller.view.insertSubview(display, belowSubview: input)
        display.removeFromSuperview()
        #expect(input.isFirstResponder)
        input.removeFromSuperview()
        input.requestKeyboardFocus()
        controller.view.addSubview(input)
        for _ in 0..<100 {
            if input.isFirstResponder { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(input.isFirstResponder)
        // A permission overlay cancels queued focus, including reconnect requests.
        input.keyboardFocusAllowed = false
        input.requestKeyboardFocus()
        #expect(!input.isFirstResponder)
        #expect(!input.canBecomeFirstResponder)
        input.keyboardFocusAllowed = true
        await Task.yield()
        #expect(!input.isFirstResponder)
        input.requestKeyboardFocus()
        for _ in 0..<100 {
            if input.isFirstResponder { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(input.isFirstResponder)
        let draft = DirectInputDraftTextView(frame: input.frame)
        draft.text = "unfinished draft"
        controller.view.addSubview(draft)
        draft.becomeFirstResponder()
        draft.keyboardFocusAllowed = false
        #expect(!draft.isFirstResponder)
        #expect(!draft.canBecomeFirstResponder)
        #expect(draft.text == "unfinished draft")
    }

    @Test func terminalDefaultTextContrastsWithExplicitBackgrounds() throws {
        for appearance in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: appearance)
            for (codes, expected) in [("48;5;237", UIColor.white), ("48;2;68;68;68", .white),
                                      ("40", .white), ("107", .black), ("48;2;240;240;240", .black)] {
                let rendered = TerminalTextRenderer.render("\u{1B}[\(codes)mtext")
                let foreground = try #require(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
                #expect(foreground.resolvedColor(with: traits) == expected)
                #expect(rendered.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
            }
            let rendered = TerminalTextRenderer.render("\u{1B}[48;5;237;30mA\u{1B}[39mB\u{1B}[49mC\u{1B}[48;5;237mD\u{1B}[0mE")
            for (index, expected) in [(0, UIColor.black), (1, .white),
                                      (2, UIColor.label.resolvedColor(with: traits)), (3, .white),
                                      (4, UIColor.label.resolvedColor(with: traits))] {
                let foreground = try #require(rendered.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor)
                #expect(foreground.resolvedColor(with: traits) == expected)
            }
            let explicit = TerminalTextRenderer.render("\u{1B}[48;5;237;38;2;12;34;56mX")
            let foreground = try #require(explicit.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
            #expect(foreground.resolvedColor(with: traits) == UIColor(red: 12/255, green: 34/255, blue: 56/255, alpha: 1))
            let reversed = TerminalTextRenderer.render("\u{1B}[48;2;68;68;68;7mX")
            let reverseBackground = try #require(reversed.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? UIColor)
            #expect(reverseBackground.resolvedColor(with: traits) == .white)
        }
    }

    @Test func terminalStylesAndLinksSurviveRendering() throws {
        let text = "\u{1B}[7mselected\u{1B}[27m normal \u{1B}[48;5;21mblue\u{1B}[m https://example.com/path\n\u{1B}]8;;https://example.org\u{1B}\\日本語リンク\u{1B}]8;;\u{1B}\\"
        let rendered = TerminalTextRenderer.render(text)
        #expect(!rendered.string.contains("\u{1B}"))
        #expect(rendered.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        #expect(rendered.attribute(.backgroundColor, at: 9, effectiveRange: nil) == nil)
        let plain = (rendered.string as NSString).range(of: "https://example.com/path")
        #expect((rendered.attribute(.link, at: plain.location, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com/path")
        let named = (rendered.string as NSString).range(of: "日本語リンク")
        #expect((rendered.attribute(.link, at: named.location, effectiveRange: nil) as? URL)?.absoluteString == "https://example.org")
        let blue = (rendered.string as NSString).range(of: "blue")
        #expect(rendered.attribute(.backgroundColor, at: blue.location, effectiveRange: nil) as? UIColor == UIColor(red: 0, green: 0, blue: 1, alpha: 1))
    }

    @Test func copyModeSelectionAndCursorUseTheVisibleGrid() throws {
        let cursor = try JSONDecoder().decode(PaneCursorState.self, from: Data(#"{"x":3,"row_from_bottom":1,"pane_width":80,"visible":true,"copy_mode":true,"selection":[{"row_from_bottom":1,"start_x":1,"end_x":5}]}"#.utf8))
        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 400, height: 100))
        textView.attributedText = TerminalTextRenderer.render("a日本b\nnext\n")
        let coordinator = ZoomableTextView.Coordinator()
        let caret = UIView()
        textView.addSubview(caret)
        coordinator.cursorView = caret
        coordinator.updateCursor(cursor, in: textView, force: true)
        #expect(!caret.isHidden)
        let highlights = textView.subviews.filter { $0.backgroundColor == UIColor.systemBlue.withAlphaComponent(0.3) }
        #expect(highlights.count == 1)
        #expect(try #require(highlights.first).frame.width > 0)
        coordinator.updateCursor(PaneCursorState(x: 0, rowFromBottom: 0, paneWidth: 80, visible: true), in: textView, force: false)
        #expect(textView.subviews.filter { $0.backgroundColor == UIColor.systemBlue.withAlphaComponent(0.3) }.isEmpty)
    }

    @Test func permissionChoicesMatchTheVisibleMenu() {
        let choices = PermissionChoice.parse("\u{1B}[32m❯ 1. 今回だけ許可\u{1B}[0m\n  2. このセッションでは許可\n  3. 拒否")
        #expect(choices.map(\.number) == ["1", "2", "3"])
        #expect(choices.map(\.label) == ["今回だけ許可", "このセッションでは許可", "拒否"])
        #expect(choices.first?.selected == true)
        #expect(PermissionChoice.parse("1. Build\n2. Test").isEmpty)
        #expect(PermissionChoice.parse("❯ 1. Yes\n3. No").isEmpty)
        #expect(PermissionChoice.parse("❯ 1. Yes\n❯ 2. No").isEmpty)
        let newer = PermissionChoice.parse("❯ 1. Old\n2. Old deny\nNew request\n1) Allow\n› 2) Deny")
        #expect(newer.map(\.label) == ["Allow", "Deny"])
        #expect(newer.last?.selected == true)
        let wrapped = PermissionChoice.parse("❯ 1. Allow once\n2. Always allow commands\n    starting with swift test\n3. Deny")
        #expect(wrapped.count == 3)
        #expect(wrapped[1].label == "Always allow commands starting with swift test")
    }

    @Test func codexCommandApprovalChoicesIncludeWrappedScopeAndIgnoreEmptyGrid() {
        let prompt = """
        Would you like to run the following command?
        Environment: local
        Reason: Build the app
        $ xcodebuild -project App.xcodeproj

        \u{1B}[44m› 1. Yes, proceed (y)\u{1B}[0m
          2. Yes, and don't ask again for commands that start with `xcodebuild
          -project App.xcodeproj` (p)
          3. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel
        """ + String(repeating: " \n", count: 100)
        let choices = PermissionChoice.parse(prompt)
        #expect(choices.count == 3)
        #expect(choices.first?.label == "Yes, proceed (y)")
        #expect(choices.dropFirst().first?.label.hasSuffix("-project App.xcodeproj` (p)") == true)
        #expect(choices.last?.label == "No, and tell Codex what to do differently (esc)")
    }

    @Test func codexToolApprovalStopsAtSubmitFooter() {
        let choices = PermissionChoice.parse("""
        Allow Vercel to run tool "vercel.update_project"?
        › 1. Allow
          2. Allow for this session
          3. Always allow
          4. Cancel
        enter to submit | esc to cancel
        1. Older output
        """)
        #expect(choices.map(\.number) == ["1", "2", "3", "4"])
        #expect(choices.last?.label == "Cancel")
    }

    @Test func permissionSwipeUsesDistanceAndMomentumWithoutAccidentalPaging() {
        #expect(PermissionPaging.swipeStep(translation: -130, predicted: -140, height: 700) == 1)
        #expect(PermissionPaging.swipeStep(translation: 50, predicted: 350, height: 700) == -1)
        #expect(PermissionPaging.swipeStep(translation: -30, predicted: -60, height: 700) == 0)
        #expect(PermissionPaging.swipeStep(translation: 5, predicted: 400, height: 700) == 0)
        #expect(PermissionPaging.swipeStep(translation: -30, predicted: 400, height: 700) == 0)
    }

    @Test func permissionPagingKeepsSelectionAndAdvancesAfterResolution() {
        #expect(PermissionPaging.selection(current: "b", old: ["a", "b", "c"], new: ["a", "c"]) == "c")
        #expect(PermissionPaging.selection(current: "c", old: ["a", "b", "c"], new: ["a", "b"]) == "b")
        #expect(PermissionPaging.selection(current: "b", old: ["a", "b"], new: ["new", "a", "b"]) == "b")
        #expect(PermissionPaging.selection(current: "a", old: ["a"], new: []) == nil)
    }

    @Test func permissionStatusTracksOtherPanesAndRejectsOldServerResponses() throws {
        let state = PermissionStatus()
        state.reset(serverID: "one")
        let data = Data(#"[{"target":"work:0.0","tool":"Bash","received_at":123},{"target":"work:1.0","tool":"Edit","received_at":124}]"#.utf8)
        let entries = try JSONDecoder().decode([PermissionAttention].self, from: data)
        state.update(entries, serverID: "one")
        #expect(state.isWaiting("work:0.0"))
        #expect(state.isWaiting("work:1.0"))
        #expect(!state.isWaiting("work:2.0"))
        state.reset(serverID: "two")
        state.update(entries, serverID: "one")
        #expect(state.entries.isEmpty)
        state.update(entries, serverID: "two")
        state.update([], serverID: "two")
        #expect(state.entries.isEmpty)
    }

    @Test func reviewPromptFiresOnlyOnTheTenthAnswer() throws {
        let suite = "ReattachTests.review.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prompts = (1...25).map { _ in ReviewPrompt.recordAnswer(defaults: defaults) }
        #expect(prompts.indices.filter { prompts[$0] } == [ReviewPrompt.threshold - 1])
    }

    @Test func lastPanePersistsSeparatelyForEachServer() throws {
        let suite = "ReattachTests.lastPane.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PaneSelectionStore(defaults: defaults)
        #expect(store.target(for: "one") == nil)
        store.save("work:1.0", for: "one")
        store.save("work:2.1", for: "two")
        let reopened = PaneSelectionStore(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(reopened.target(for: "one") == "work:1.0")
        #expect(reopened.target(for: "two") == "work:2.1")
        reopened.save(nil, for: "one")
        #expect(reopened.target(for: "one") == nil)
        #expect(reopened.target(for: "two") == "work:2.1")
    }

    @Test func paneRestorationRequiresAnExistingExactTarget() {
        let pane = Pane(index: 0, active: false, target: "work:1.0", currentPath: "/tmp")
        let sessions = [Session(name: "work", attached: true, windows: [
            Window(index: 1, name: "editor", active: false, panes: [pane])
        ])]
        let restored = PaneNavigationItem.matching(target: "work:1.0", in: sessions)
        #expect(restored?.pane == pane)
        #expect(restored?.windowName == "editor")
        #expect(PaneNavigationItem.matching(target: "deleted:1.0", in: sessions) == nil)
        #expect(PaneNavigationItem.matching(target: "work:1.0", in: []) == nil)
    }

    @Test func synchronizedRestorationFollowsCurrentSessionSelection() {
        let previous = Pane(index: 0, active: true, target: "work:1.0", currentPath: "/tmp")
        let current = Pane(index: 1, active: true, target: "work:2.1", currentPath: "/tmp")
        let sessions = [Session(name: "work", attached: true, windows: [
            Window(index: 1, name: "previous", active: false, panes: [previous]),
            Window(index: 2, name: "current", active: true, panes: [current])
        ])]
        #expect(PaneNavigationItem.restoring(target: previous.target, in: sessions, synchronize: true)?.pane == current)
        #expect(PaneNavigationItem.restoring(target: previous.target, in: sessions, synchronize: false)?.pane == previous)
        // A removed or renumbered saved window must not redirect the host.
        #expect(PaneNavigationItem.restoring(target: "work:9.0", in: sessions, synchronize: true)?.pane == current)
        #expect(PaneNavigationItem.restoring(target: "work:9.0", in: sessions, synchronize: false) == nil)
        #expect(PaneNavigationItem.restoring(target: "missing:1.0", in: sessions, synchronize: true) == nil)
    }

    @Test func selectionPreferenceDecodesOlderConfigurationAndPersistsIndependently() throws {
        let legacy = Data(#"{"serverURL":"http://localhost:8080","deviceToken":"test","deviceId":"test","deviceName":"phone","serverName":"server","registeredAt":0}"#.utf8)
        var config = try JSONDecoder().decode(ServerConfig.self, from: legacy)
        #expect(config.synchronizeSelection == nil)
        #expect((config.synchronizeSelection ?? true) == true)
        config.synchronizeSelection = false
        let restored = try JSONDecoder().decode(ServerConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.synchronizeSelection == false)
        #expect(try JSONDecoder().decode(ServerConfig.self, from: legacy).synchronizeSelection == nil)
    }

    @Test func independentSelectionCapabilityAndWindowRequest() throws {
        let legacy = try JSONDecoder().decode(PaneStreamResponse.self, from: Data(#"{"type":"ready","tmux_keys":true}"#.utf8))
        #expect(legacy.independentSelection == nil)
        let ready = try JSONDecoder().decode(PaneStreamResponse.self, from: Data(#"{"type":"ready","tmux_keys":true,"independent_selection":true}"#.utf8))
        #expect(ready.independentSelection == true)
        let request = CreateWindowRequest(target: "work:1.0", independent: true)
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["independent"] as? Bool == true)
        #expect(object["target"] as? String == "work:1.0")
    }

    @Test func paneSplitCapability() throws {
        let legacy = try JSONDecoder().decode(PaneStreamResponse.self, from: Data(#"{"type":"ready","tmux_keys":true,"clipboard":true}"#.utf8))
        #expect(legacy.paneSplit == nil)
        let ready = try JSONDecoder().decode(PaneStreamResponse.self, from: Data(#"{"type":"ready","pane_split":true}"#.utf8))
        #expect(ready.paneSplit == true)
    }

    @Test func liveOutputDoesNotInterruptScrollingOrHistoryReading() {
        let coordinator = ZoomableTextView.Coordinator()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        scroll.contentSize = CGSize(width: 600, height: 1000)
        scroll.contentOffset = CGPoint(x: 40, y: 800)
        coordinator.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 400
        coordinator.scrollToLatest(in: scroll, force: true)
        #expect(scroll.contentOffset.y == 400)
        coordinator.scrollViewDidEndDragging(scroll, willDecelerate: true)
        coordinator.scrollToLatest(in: scroll)
        #expect(scroll.contentOffset.y == 400)
        coordinator.scrollViewDidEndDecelerating(scroll)
        scroll.contentSize.height = 1200
        coordinator.scrollToLatest(in: scroll)
        #expect(scroll.contentOffset.y == 400)
        coordinator.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1000
        coordinator.scrollViewDidEndDragging(scroll, willDecelerate: false)
        scroll.contentSize.height = 1300
        coordinator.scrollToLatest(in: scroll)
        #expect(scroll.contentOffset.y == 1100)
        #expect(scroll.contentOffset.x == 40)
    }

    @Test func compositionOverlayStaysNearCursorAndInsideViewport() {
        let viewport = CGSize(width: 600, height: 400)
        let normal = CompositionPlacement.frame(cursor: CGRect(x: 100, y: 100, width: 8, height: 16), viewport: viewport)
        #expect(normal.minX == 100)
        #expect(normal.maxY == 84)
        let top = CompositionPlacement.frame(cursor: CGRect(x: 100, y: 8, width: 8, height: 16), viewport: viewport)
        #expect(top.minY == 40)
        let edge = CompositionPlacement.frame(cursor: CGRect(x: 590, y: 380, width: 8, height: 16), viewport: viewport)
        #expect(edge.maxX <= 592)
        #expect(edge.maxY < 380)
        let fallback = CompositionPlacement.frame(cursor: nil, viewport: viewport)
        #expect(fallback.minY >= 0 && fallback.maxY <= 400)
    }

    @Test func tmuxNavigationDecodingAndModeEncoding() throws {
        let data = Data(#"{"type":"navigation","state":{"pane_id":"%12","key_table":"prefix","prefix":"C-j","target":"work:2.1","window_name":"editor"}}"#.utf8)
        let response = try JSONDecoder().decode(PaneStreamResponse.self, from: data)
        #expect(response.state?.paneId == "%12")
        #expect(response.state?.target == "work:2.1")
        #expect(response.state?.keyTable == "prefix")
        let encoded = try JSONEncoder().encode(PaneStreamRequest.directMode(true))
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["type"] as? String == "direct_mode")
        #expect(object["enabled"] as? Bool == true)
    }

    @Test func keyboardZoomPreservesVisibleCursorAndReadingPosition() {
        let coordinator = ZoomableTextView.Coordinator()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.delegate = coordinator
        let text = UITextView(frame: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        scroll.addSubview(text)
        scroll.contentSize = text.bounds.size
        let cursor = UIView(frame: CGRect(x: 200, y: 300, width: 5, height: 10))
        text.addSubview(cursor)
        coordinator.cursorView = cursor
        scroll.contentOffset = CGPoint(x: 100, y: 200)
        let anchor = CGPoint(x: cursor.frame.midX, y: cursor.frame.midY)
        func screenPosition(_ point: CGPoint) -> CGPoint {
            let converted = text.convert(point, to: scroll)
            return CGPoint(x: converted.x - scroll.contentOffset.x, y: converted.y - scroll.contentOffset.y)
        }
        let before = screenPosition(anchor)
        coordinator.applyZoom(TerminalZoomRequest(multiplier: 1.25), in: scroll)
        #expect(abs(screenPosition(anchor).x - before.x) < 0.1)
        #expect(abs(screenPosition(anchor).y - before.y) < 0.1)
        coordinator.applyZoom(TerminalZoomRequest(multiplier: 1 / 1.25), in: scroll)
        #expect(abs(scroll.contentOffset.x - 100) < 0.1)
        #expect(abs(scroll.contentOffset.y - 200) < 0.1)

        cursor.isHidden = true
        let readingAnchor = text.convert(scroll.bounds.origin, from: scroll)
        coordinator.applyZoom(TerminalZoomRequest(multiplier: 1.25), in: scroll)
        #expect(abs(screenPosition(readingAnchor).x) < 0.1)
        #expect(abs(screenPosition(readingAnchor).y) < 0.1)
        coordinator.applyZoom(TerminalZoomRequest(multiplier: nil), in: scroll)
        #expect(scroll.zoomScale == 1)
    }

    @Test func cursorTracksActualGlyphsForEnglishAndJapanese() throws {
        for (line, column, offset) in [
            ("abcdefghijklmnopqrstuvwxyz", 26, 26),
            ("abc日本語def", 9, 6),
            ("日本語日本語日本語", 18, 9),
            ("e\u{301}あ", 3, 3),
            ("ｱｲｳ", 3, 3),
        ] {
            let view = UITextView(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
            view.isEditable = false
            view.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
            view.attributedText = NSAttributedString(string: line + "\n", attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 8, weight: .regular)
            ])
            view.layoutManager.ensureLayout(for: view.textContainer)
            let position = try #require(view.position(from: view.beginningOfDocument, offset: offset))
            let expected = view.caretRect(for: position)
            let cursor = PaneCursorState(x: column, rowFromBottom: 0, paneWidth: 80, visible: true)
            let actual = try #require(ZoomableTextView.Coordinator().cursorFrame(cursor, in: view))
            #expect(abs(actual.minX - expected.minX) < 0.1)
            #expect(abs(actual.minY - expected.minY) < 0.1)
        }
    }

    @Test func terminalColumnsMapWideCharactersAndTrailingSpaces() {
        #expect(TerminalColumns.location(in: "a日本b", column: 5).utf16Offset == 3)
        #expect(TerminalColumns.location(in: "a日", column: 2).extraColumns == 1)
        #expect(TerminalColumns.location(in: "日本", column: 8).extraColumns == 4)
        #expect(TerminalColumns.width(of: "か\u{3099}") == 2)
        #expect(TerminalColumns.width(of: "👩‍💻") == 2)
    }

    @Test func paneShortcutsFollowListOrderAndWrap() throws {
        let sessions = MockData.sessions
        let first = try #require(PaneNavigationItem.adjacent(to: nil, in: sessions, backward: false))
        let last = try #require(PaneNavigationItem.adjacent(to: nil, in: sessions, backward: true))
        #expect(first.pane.target == "dev:0.0")
        #expect(last.pane.target == "tools:1.0")
        #expect(PaneNavigationItem.adjacent(to: first, in: sessions, backward: true) == last)
        #expect(PaneNavigationItem.adjacent(to: last, in: sessions, backward: false) == first)
        let next = PaneNavigationItem.adjacent(to: first, in: sessions, backward: false)
        #expect(next?.pane.target == "dev:1.0")
        #expect(PaneNavigationItem.adjacent(to: next, in: sessions, backward: true) == first)
        #expect(PaneNavigationItem.adjacent(to: first, in: [], backward: false) == nil)
    }

    @Test func commandReturnSubmitsOnlyCommittedDraft() {
        var sent: [String] = []
        let view = DirectInputDraftTextView()
        view.onSendAndEnter = { sent.append($0); return true }
        view.setMarkedText("日本語", selectedRange: NSRange(location: 3, length: 0))
        view.sendDraft()
        #expect(sent.isEmpty)
        #expect(view.text == "日本語")
        view.unmarkText()
        view.sendDraft()
        #expect(sent == ["日本語"])
        #expect(view.text.isEmpty)

        view.text = "接続待ち"
        view.onSendAndEnter = { _ in false }
        view.sendDraft()
        #expect(view.text == "接続待ち")
    }

    @Test func compositionEditorRetainsConfirmedJapaneseAndReturn() {
        var draft = ""
        let coordinator = DirectInputDraftEditor.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 })
        )
        let view = UITextView()
        view.delegate = coordinator
        view.setMarkedText("日本語", selectedRange: NSRange(location: 3, length: 0))
        coordinator.textViewDidChange(view)
        view.unmarkText()
        coordinator.textViewDidChange(view)
        #expect(draft == "日本語")
        #expect(view.text == "日本語")

        view.insertText("\n")
        coordinator.textViewDidChange(view)
        #expect(draft == "日本語\n")
        #expect(view.text == "日本語\n")
    }

    @Test func directInputKeepsCompositionLocalUntilCommitted() async throws {
        var sentText: [String] = []
        var sentKeys: [String] = []
        let committed = XCTestExpectation(description: "Confirmed composition is sent")
        let coordinator = DirectInputTextViewRepresentable.Coordinator(
            onText: { sentText.append($0); committed.fulfill() },
            onKey: { key, _ in sentKeys.append(key) },
            onCompositionChanged: { _ in }
        )
        let textView = TerminalInputTextView()
        textView.setMarkedText("にほんご", selectedRange: NSRange(location: 4, length: 0))
        #expect(textView.markedTextRange != nil)
        coordinator.textViewDidChange(textView)
        try await Task.sleep(for: .milliseconds(20))
        #expect(sentText.isEmpty)
        #expect(coordinator.textView(
            textView,
            shouldChangeTextIn: NSRange(location: 4, length: 0),
            replacementText: "\n"
        ))
        #expect(sentKeys.isEmpty)

        textView.onCompositionEnded = { coordinator.textViewDidChange(textView) }
        textView.setMarkedText("日本語", selectedRange: NSRange(location: 3, length: 0))
        textView.unmarkText()
        let completion = await XCTWaiter.fulfillment(of: [committed], timeout: 3)
        #expect(completion == .completed)
        #expect(sentText == ["日本語"])
        #expect(textView.text.isEmpty)

        #expect(!coordinator.textView(
            textView,
            shouldChangeTextIn: NSRange(location: 0, length: 0),
            replacementText: "\n"
        ))
        #expect(sentKeys == ["enter"])
    }

    @Test func directTextMessageEncoding() throws {
        let data = try JSONEncoder().encode(PaneStreamRequest.directText("hello"))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["type"] as? String == "text")
        #expect(object["text"] as? String == "hello")
        #expect(object["key"] == nil)
    }

    @Test func directInputWaitsForMarkedTextAndKeepsTextBeforeEnter() async throws {
        var events: [String] = []
        let coordinator = DirectInputTextViewRepresentable.Coordinator(
            onText: { events.append($0) },
            onKey: { key, _ in events.append(key) },
            onCompositionChanged: { _ in }
        )
        let textView = TerminalInputTextView()
        textView.text = "に"
        coordinator.textViewDidChange(textView)
        textView.setMarkedText("日本語", selectedRange: NSRange(location: 3, length: 0))
        try await Task.sleep(for: .milliseconds(20))
        #expect(events.isEmpty)
        #expect(!textView.text.isEmpty)

        textView.unmarkText()
        textView.text = "日本語"
        coordinator.textViewDidChange(textView)
        coordinator.sendKey("enter", modifiers: [], from: textView)
        try await Task.sleep(for: .milliseconds(20))
        #expect(events == ["日本語", "enter"])
    }

    @Test func modifiedKeyMessageEncoding() throws {
        let request = PaneStreamRequest.key("left", modifiers: ["control", "shift"])
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["type"] as? String == "key")
        #expect(object["key"] as? String == "left")
        #expect(object["modifiers"] as? [String] == ["control", "shift"])
    }

    @Test func controlCharacterMapsToTerminalKey() throws {
        let mapped = try #require(DirectInputKeyMapper.modifiedCharacter(
            keyCode: .keyboardC,
            charactersIgnoringModifiers: "\u{3}",
            modifiers: .control
        ))

        #expect(mapped.key == "c")
        #expect(mapped.modifiers == ["control"])
    }

    @Test func accessoryControlAppliesToTheNextTypedCharacter() {
        #expect(TerminalAccessoryKeys.controlKey(for: "B") == "b")
        #expect(TerminalAccessoryKeys.controlKey(for: " ") == "space")
        #expect(TerminalAccessoryKeys.controlKey(for: "[") == "[")
        #expect(TerminalAccessoryKeys.controlKey(for: "1") == nil)
        #expect(TerminalAccessoryKeys.controlKey(for: "ls") == nil)
        #expect(TerminalAccessoryKeys.controlKey(for: "あ") == nil)
    }

    @Test func inputSourceShortcutsAreNotSentToTerminal() {
        for characters in [" ", "\u{0}", ""] {
            for modifiers: UIKeyModifierFlags in [.control, [.control, .shift]] {
                #expect(DirectInputKeyMapper.modifiedCharacter(
                    keyCode: .keyboardSpacebar,
                    charactersIgnoringModifiers: characters,
                    modifiers: modifiers
                ) == nil)
            }
        }
    }

    @Test func altSpaceStillMapsToTerminal() throws {
        let mapped = try #require(DirectInputKeyMapper.modifiedCharacter(
            keyCode: .keyboardSpacebar,
            charactersIgnoringModifiers: " ",
            modifiers: .alternate
        ))
        #expect(mapped.key == "space")
        #expect(mapped.modifiers == ["alt"])
    }

    @Test func controlLetterFallsBackToHIDUsage() throws {
        let mapped = try #require(DirectInputKeyMapper.modifiedCharacter(
            keyCode: .keyboardD,
            charactersIgnoringModifiers: "",
            modifiers: .control
        ))

        #expect(mapped.key == "d")
        #expect(mapped.modifiers == ["control"])
    }

    @Test func cursorMessageDecoding() throws {
        let data = Data(
            #"{"type":"cursor","cursor":{"x":12,"row_from_bottom":2,"pane_width":80,"visible":true}}"#
                .utf8
        )
        let response = try JSONDecoder().decode(PaneStreamResponse.self, from: data)

        #expect(response.type == "cursor")
        #expect(response.cursor == PaneCursorState(
            x: 12,
            rowFromBottom: 2,
            paneWidth: 80,
            visible: true
        ))
    }

    @Test func directInputActivityLabelsTerminalKeys() {
        #expect(
            DirectInputView.activityLabel(for: "c", modifiers: ["control"])
                == "Ctrl-C"
        )
        #expect(
            DirectInputView.activityLabel(for: "left", modifiers: [])
                == "←"
        )
    }

}

@MainActor
private final class RecoverySocket: PaneStreamSocket {
    var incoming: [URLSessionWebSocketTask.Message] = []
    var receiver: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    var blockedSend: CheckedContinuation<Void, Error>?
    var sent: [String] = []
    var cancelled = false
    var respondsToPing = true
    var blockNextSend = false

    init(ready: Bool = true) {
        if ready { incoming = [.string(#"{"type":"ready","tmux_keys":true,"independent_selection":true}"#)] }
    }
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        cancelled = true
        receiver?.resume(throwing: URLError(.cancelled))
        receiver = nil
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        if cancelled { throw URLError(.cancelled) }
        if !incoming.isEmpty { return incoming.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        if cancelled { throw URLError(.cancelled) }
        if case .string(let text) = message { sent.append(text) }
        if blockNextSend {
            blockNextSend = false
            try await withCheckedThrowingContinuation { blockedSend = $0 }
        }
    }
    var pendingPong: (@Sendable (Error?) -> Void)?
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        if respondsToPing { pongReceiveHandler(nil) }
        else { pendingPong = pongReceiveHandler }
    }
}

@MainActor
@Suite(.serialized)
struct StreamRecoveryTests {
    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for stream state", sourceLocation: sourceLocation)
    }

    @Test func slowResponseWarningRecoversAndIgnoresOldConnections() async throws {
        let first = RecoverySocket()
        first.respondsToPing = false
        let second = RecoverySocket()
        var attempts = 0
        // The test must answer the late pong before the next heartbeat replaces the
        // connection, and a prompt pong must beat the threshold, even when the
        // simulator is busy running other suites.
        let model = PaneDetailViewModel(target: "probe", heartbeatInterval: .seconds(1),
                                        retryInterval: .milliseconds(5), slowResponseThreshold: .milliseconds(150)) { _, _ in
            attempts += 1
            return attempts == 1 ? first : second
        }
        defer { model.stopStreaming() }
        await model.startStreaming()
        try await waitUntil { model.isConnectionSlow }
        #expect(model.isStreamConnected)
        #expect(!model.isReconnecting)
        let oldPong = try #require(first.pendingPong)
        first.respondsToPing = true
        oldPong(nil)
        try await Task.sleep(for: .milliseconds(5))
        #expect(model.isConnectionSlow)
        try await waitUntil { !model.isConnectionSlow }
        first.respondsToPing = false
        try await waitUntil { model.isConnectionSlow }
        try await waitUntil { attempts == 2 && model.isStreamConnected }
        #expect(!model.isConnectionSlow)
        oldPong(nil)
        try await Task.sleep(for: .milliseconds(5))
        #expect(!model.isConnectionSlow)
        model.stopStreaming()
        #expect(!model.isConnectionSlow)
        #expect(!model.isReconnecting)
    }

    @Test func changingSelectedPaneRoutesInputOnlyToTheNewStream() async throws {
        let first = RecoverySocket()
        let second = RecoverySocket()
        var targets: [String] = []
        let model = PaneDetailViewModel(target: "work:0.0") { target, independent in
            targets.append(target)
            #expect(independent)
            return targets.count == 1 ? first : second
        }
        defer { model.stopStreaming() }
        model.setDirectMode(true)
        await model.openPane("work:0.0", synchronize: false)
        try await waitUntil { model.isStreamConnected }
        model.queueDirectText("old pending input")
        await model.openPane("work:0.2", synchronize: false)
        try await waitUntil { targets.count == 2 && model.isStreamConnected }
        model.queueDirectText("new pane input")
        model.flushDirectInput()
        try await waitUntil { second.sent.contains { $0.contains("new pane input") } }
        #expect(targets == ["work:0.0", "work:0.2"])
        #expect(first.cancelled)
        #expect(!first.sent.contains { $0.contains("new pane input") })
        #expect(!second.sent.contains { $0.contains("old pending input") })
    }

    @Test func reconnectingStatusClearsAfterRecoveryAndIntentionalStop() async throws {
        let first = RecoverySocket()
        let second = RecoverySocket()
        var attempts = 0
        let model = PaneDetailViewModel(target: "probe", retryInterval: .milliseconds(100)) { _, _ in
            attempts += 1
            return attempts == 1 ? first : second
        }
        defer { model.stopStreaming() }
        #expect(!model.isReconnecting)
        await model.startStreaming()
        try await waitUntil { model.isStreamConnected && first.receiver != nil }
        #expect(!model.isReconnecting)
        first.receiver?.resume(throwing: URLError(.networkConnectionLost))
        first.receiver = nil
        try await waitUntil { model.isReconnecting }
        #expect(!model.isStreamConnected)
        try await waitUntil { attempts == 2 && model.isStreamConnected }
        #expect(!model.isReconnecting)
        try await waitUntil { second.receiver != nil }
        second.receiver?.resume(throwing: URLError(.networkConnectionLost))
        second.receiver = nil
        try await waitUntil { model.isReconnecting }
        model.stopStreaming()
        #expect(!model.isReconnecting)
        #expect(!model.isStreamConnected)
    }

    @Test func silentHandshakeIsReplaced() async throws {
        let first = RecoverySocket(ready: false)
        let second = RecoverySocket()
        var attempts = 0
        let model = PaneDetailViewModel(target: "probe", heartbeatInterval: .milliseconds(40), retryInterval: .milliseconds(5)) { _, _ in
            attempts += 1
            return attempts == 1 ? first : second
        }
        defer { model.stopStreaming() }
        await model.startStreaming()
        try await waitUntil { attempts == 2 && model.isStreamConnected }
        #expect(first.cancelled)
        #expect(!second.cancelled)
    }

    @Test func lostPongReconnectsWithoutReplayingQueuedInputOrAcceptingOldFailure() async throws {
        let first = RecoverySocket()
        first.respondsToPing = false
        let second = RecoverySocket()
        var attempts = 0
        let model = PaneDetailViewModel(target: "probe", heartbeatInterval: .milliseconds(80), retryInterval: .milliseconds(5)) { _, _ in
            attempts += 1
            return attempts == 1 ? first : second
        }
        defer { model.stopStreaming() }
        model.setDirectMode(true)
        await model.startStreaming()
        try await waitUntil { model.isStreamConnected }
        first.blockNextSend = true
        model.queueDirectKey("left")
        try await waitUntil { first.blockedSend != nil }
        model.queueDirectText("old input")
        model.flushDirectInput()
        try await waitUntil { attempts == 2 && model.isStreamConnected }
        first.blockedSend?.resume(throwing: URLError(.networkConnectionLost))
        first.blockedSend = nil
        model.queueDirectText("new input")
        model.flushDirectInput()
        try await waitUntil { second.sent.contains { $0.contains("new input") } }
        #expect(!second.sent.contains { $0.contains("old input") })
        #expect(!second.cancelled)
        #expect(model.isStreamConnected)
        let mode = try JSONDecoder().decode(PaneStreamRequest.self, from: Data(second.sent[0].utf8))
        #expect(mode.type == "direct_mode" && mode.enabled == true)
    }

    @Test func copyRequestAndResponsePreserveUnicodeAndNewlines() throws {
        let data = try JSONEncoder().encode(PaneStreamRequest.copySelection)
        #expect(try JSONDecoder().decode(PaneStreamRequest.self, from: data).type == "copy_selection")
        let response = try JSONDecoder().decode(PaneStreamResponse.self, from: Data(#"{"type":"clipboard","text":"日本語\nnext","error":null}"#.utf8))
        #expect(response.text == "日本語\nnext")
    }
}

@Suite(.serialized)
struct NoiseKeyStoreTests {
    @Test func relayServerReadsItsDeviceKeyFromTheKeychain() throws {
        let deviceID = "test-\(UUID().uuidString)"
        defer { NoiseKeyStore.delete(for: deviceID) }
        let deviceKey = NoiseKeyPair()
        let machineKey = NoiseKeyPair().publicKey
        var server = ServerConfig(serverURL: "wss://relay.example/machines/abc/devices", deviceToken: "token",
                                  deviceId: deviceID, deviceName: "iPhone", serverName: "Mac",
                                  registeredAt: Date(), machineKey: machineKey.base64EncodedString())
        #expect(server.relay == nil)

        #expect(NoiseKeyStore.save(deviceKey.privateKeyData, for: deviceID))
        #expect(server.relay?.deviceKey.publicKey == deviceKey.publicKey)
        let replacement = NoiseKeyPair()
        #expect(NoiseKeyStore.save(replacement.privateKeyData, for: deviceID))
        #expect(server.relay?.deviceKey.publicKey == replacement.publicKey)

        server.noisePrivateKey = deviceKey.privateKeyData.base64EncodedString()
        #expect(server.relay?.deviceKey.publicKey == deviceKey.publicKey)
        server.noisePrivateKey = nil
        let encoded = try #require(String(data: JSONEncoder().encode(server), encoding: .utf8))
        #expect(!encoded.contains(replacement.privateKeyData.base64EncodedString()))

        NoiseKeyStore.delete(for: deviceID)
        #expect(NoiseKeyStore.load(for: deviceID) == nil)
        #expect(server.relay == nil)
    }

    @Test func offlineMachineHasAReadableError() {
        let message = NoiseChannelError.machineOffline.localizedDescription
        #expect(message.contains("Reattach Anywhere"))
        #expect(NoiseChannelError.closed.errorDescription == nil)
    }
}


struct RelayURLTests {
    @Test func tellsTheAnywhereRelayFromYourOwn() throws {
        let anywhere = try #require(URL(string: "wss://anywhere.tmux.kumabook.tokyo/machines/abcdefghijklmnop/devices"))
        let own = try #require(URL(string: "wss://reattach-relay.example.workers.dev/machines/abcdefghijklmnop/devices"))
        let lan = try #require(URL(string: "ws://192.168.1.2:8788/noise"))
        #expect(anywhere.isAnywhereRelay && !anywhere.isOwnRelay)
        #expect(own.isOwnRelay && !own.isAnywhereRelay)
        #expect(!lan.isOwnRelay && !lan.isAnywhereRelay)
    }
}
