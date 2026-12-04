import XCTest
import CoreGraphics
@testable import Multiplexer
@testable import ADBManager
@testable import StreamDecoder
@testable import RemoteInputInjector

final class JyncProtocolTests: XCTestCase {

    func testWireFrameRoundTripAndFragmentedParsing() throws {
        let frame1 = WireFrame(
            channel: .control,
            type: ControlOpcode.hello.rawValue,
            sequence: 7,
            payload: Data("{\"protocolVersion\":1}".utf8)
        )
        let frame2 = WireFrame(
            channel: .input,
            type: InputOpcode.macMouseMove.rawValue,
            sequence: 8,
            payload: MacMouseMoveEvent(dx: -12, dy: 24).encode()
        )

        var combined = frame1.encode()
        combined.append(frame2.encode())

        // Feed byte-by-byte to verify partial reads and coalesced frames.
        var parser = WireFrameParser()
        var decoded: [WireFrame] = []
        for byte in combined {
            parser.append(Data([byte]))
            decoded.append(contentsOf: try parser.nextFrames())
        }

        XCTAssertEqual(decoded, [frame1, frame2])
    }

    func testWireFrameRejectsInvalidMagic() {
        var parser = WireFrameParser()
        parser.append(Data([0x00, 0x00, 0x01, 0x01, 0, 0, 0, 0, 0, 0, 0, 1]))
        XCTAssertThrowsError(try parser.nextFrames()) { error in
            XCTAssertEqual(error as? WireFrameError, .invalidMagic(0x00, 0x00))
        }
    }

    func testBinaryInputCodecs() {
        let touch = AndroidTouchEvent(action: .move, normX: 32768, normY: 16384)
        XCTAssertEqual(touch.encode().count, 5)
        XCTAssertEqual(AndroidTouchEvent.decode(from: touch.encode()), touch)

        let scroll = AndroidScrollEvent(normX: 1000, normY: 2000, dx: -15, dy: 40)
        XCTAssertEqual(scroll.encode().count, 8)
        XCTAssertEqual(AndroidScrollEvent.decode(from: scroll.encode()), scroll)

        let move = MacMouseMoveEvent(dx: -320, dy: 512)
        XCTAssertEqual(move.encode().count, 4)
        XCTAssertEqual(MacMouseMoveEvent.decode(from: move.encode()), move)

        let click = MacMouseButtonEvent(button: .right, state: .click)
        XCTAssertEqual(click.encode(), Data([1, 2]))
        XCTAssertEqual(MacMouseButtonEvent.decode(from: click.encode()), click)

        let macScroll = MacScrollEvent(dx: 4, dy: -28)
        XCTAssertEqual(MacScrollEvent.decode(from: macScroll.encode()), macScroll)

        let key = MacKeyEvent(state: .press, keyCode: 49, modifiers: [.command, .shift])
        XCTAssertEqual(key.encode().count, 5)
        XCTAssertEqual(MacKeyEvent.decode(from: key.encode()), key)
    }

    func testVideoPacketRoundTrip() {
        let annexB = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84])
        let packet = VideoPacket(ptsUs: 123_456_789, annexBData: annexB)
        let decoded = VideoPacket.decode(from: packet.encode())
        XCTAssertEqual(decoded, packet)
    }

    func testAnnexBParserSplitsAndPacksAVCC() {
        // 4-byte start code SPS (0x67) + 3-byte start code PPS (0x68) + IDR (0x65)
        let stream = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E,
            0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
            0x00, 0x00, 0x00, 0x01, 0x65, 0xAA, 0xBB
        ])
        let units = AnnexBParser.splitNALUnits(stream)
        XCTAssertEqual(units.count, 3)
        XCTAssertEqual(units[0].h264Type, 7)
        XCTAssertEqual(units[1].h264Type, 8)
        XCTAssertEqual(units[2].h264Type, 5)

        let avcc = AnnexBParser.packLengthPrefixed([units[2]])
        XCTAssertEqual(avcc, Data([0x00, 0x00, 0x00, 0x03, 0x65, 0xAA, 0xBB]))
    }

    func testADBDeviceParser() {
        let sample = """
        List of devices attached
        192.168.1.42:37891     device product:caiman model:Pixel_9_Pro device:caiman transport_id:4
        adb-39181FDH-abc._adb-tls-connect._tcp unauthorized transport_id:5
        """
        let devices = ADBDeviceParser.parse(output: sample)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0].serial, "192.168.1.42:37891")
        XCTAssertTrue(devices[0].isOnline)
        XCTAssertEqual(devices[0].displayName, "Pixel 9 Pro")
        XCTAssertFalse(devices[1].isOnline)
    }

    func testCGEventModifierMapping() {
        let flags = RemoteInputInjector.cgEventFlags(for: [.command, .option])
        XCTAssertTrue(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskAlternate))
        XCTAssertFalse(flags.contains(.maskShift))
        XCTAssertFalse(flags.contains(.maskControl))
    }

    func testMacGestureAndDeckProtocolCodecs() throws {
        XCTAssertEqual(MacGestureKind(rawValue: 0x01), .missionControl)
        XCTAssertEqual(MacGestureKind(rawValue: 0x0A), .navForward)
        XCTAssertEqual(InputOpcode.macGesture.rawValue, 0x15)

        let win = DeckWindowItem(
            windowId: 901,
            pid: 4242,
            title: "GitHub — jync",
            isFocused: true,
            isMinimized: false,
            isFullscreen: true,
            displayIndex: 2,
            isOnOtherSpace: false
        )
        let item = DeckAppItem(
            bundleId: "com.apple.Safari",
            name: "Safari",
            isRunning: true,
            isMinimized: false,
            isFullscreen: true,
            isFrontmost: true,
            displayIndex: 2,
            displayCount: 2,
            isOnOtherSpace: false,
            windows: [win],
            iconPngBase64: nil
        )
        let state = DeckStateMessage(apps: [item])
        let encodedState = try JSONEncoder().encode(state)
        let decodedState = try JSONDecoder().decode(DeckStateMessage.self, from: encodedState)
        XCTAssertEqual(decodedState.apps.count, 1)
        XCTAssertEqual(decodedState.apps[0].bundleId, "com.apple.Safari")
        XCTAssertTrue(decodedState.apps[0].isFullscreen)
        XCTAssertEqual(decodedState.apps[0].displayIndex, 2)
        XCTAssertEqual(decodedState.apps[0].displayCount, 2)
        XCTAssertEqual(decodedState.apps[0].windows?.first?.windowId, 901)
        XCTAssertEqual(decodedState.apps[0].windows?.first?.title, "GitHub — jync")

        let action = DeckActionRequest(
            bundleId: "com.apple.Safari",
            action: .smartTap,
            windowId: 901,
            pid: 4242,
            windowTitle: "GitHub — jync"
        )
        let encodedAction = try JSONEncoder().encode(action)
        let decodedAction = try JSONDecoder().decode(DeckActionRequest.self, from: encodedAction)
        XCTAssertEqual(decodedAction.action, .smartTap)
        XCTAssertEqual(decodedAction.windowId, 901)
        XCTAssertEqual(DeckActionKind.moveToNextDisplay.rawValue, "moveToNextDisplay")
        XCTAssertEqual(DeckActionKind.moveToLeftDisplay.rawValue, "moveToLeftDisplay")
        XCTAssertEqual(DeckActionKind.moveToRightDisplay.rawValue, "moveToRightDisplay")
        XCTAssertEqual(DeckActionKind.closeWindow.rawValue, "closeWindow")
        XCTAssertEqual(ControlOpcode.deckState.rawValue, 0x40)
        XCTAssertEqual(ControlOpcode.deckAction.rawValue, 0x41)

        let fg = ForegroundAppEvent(packageName: "com.whatsapp", isHome: false)
        let encodedFg = try JSONEncoder().encode(fg)
        let decodedFg = try JSONDecoder().decode(ForegroundAppEvent.self, from: encodedFg)
        XCTAssertEqual(decodedFg, fg)
        XCTAssertEqual(ControlOpcode.foregroundApp.rawValue, 0x16)
    }

    func testDeckPhantomWindowFilteringAndWindowMenuParsing() {
        let screens = [
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            CGRect(x: 0, y: 0, width: 1920, height: 1080)
        ]
        let primaryHeight: CGFloat = 1080

        // macOS default hidden 500x500 backing window at (0, primaryHeight - 500) -> phantom
        XCTAssertTrue(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 0, y: 580, width: 500, height: 500),
            isOnscreen: false,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))

        // Chrome fullscreen toolbar overlay NSToolbarFullScreenWindow (1920x158 and 1920x180 at top) -> phantom
        XCTAssertTrue(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 0, y: 0, width: 1920, height: 158),
            isOnscreen: true,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))
        XCTAssertTrue(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 0, y: 0, width: 1920, height: 180),
            isOnscreen: true,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))

        // Zero-alpha window -> phantom
        XCTAssertTrue(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 100, y: 100, width: 1000, height: 700),
            isOnscreen: true,
            alpha: 0.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))

        // Real Chrome fullscreen window (1920x958 below toolbar), Proton Authenticator (1452x1001), Antigravity (1920x1080) -> kept
        XCTAssertFalse(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 0, y: 122, width: 1920, height: 958),
            isOnscreen: true,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))
        XCTAssertFalse(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: 234, y: 30, width: 1452, height: 1001),
            isOnscreen: false,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))
        XCTAssertFalse(MacDeckManager.isLikelyPhantomCGWindow(
            rect: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            isOnscreen: false,
            alpha: 1.0,
            primaryHeight: primaryHeight,
            screenFrames: screens
        ))

        // Chrome Window menu with macOS 15+/26+ "Move All to <Display>" at the bottom
        let chromeMenu: [WindowMenuEntry] = [
            WindowMenuEntry(title: "Minimize", hasCmdShortcut: true),
            WindowMenuEntry(title: "Zoom"),
            WindowMenuEntry(title: "Move & Resize", hasSubmenu: true),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "Always Show Toolbar in Full Screen", markChar: "✓"),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "Bring All to Front"),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "(21) GTA 6 First Major Update - YouTube", markChar: "✓"),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "Move to Built-in Display"),
            WindowMenuEntry(title: "Move All to DELL S2721HGF (2)")
        ]
        XCTAssertEqual(
            MacDeckManager.extractWindowTitlesFromMenuItems(chromeMenu),
            ["(21) GTA 6 First Major Update - YouTube"]
        )

        // Multi-window IDE menu (including minimized diamond mark "♦")
        let ideMenu: [WindowMenuEntry] = [
            WindowMenuEntry(title: "Minimize", hasCmdShortcut: true),
            WindowMenuEntry(title: "Bring All to Front"),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "jync — launch.json", markChar: "✓"),
            WindowMenuEntry(title: "teef — Dockerfile", markChar: "♦"),
            WindowMenuEntry(title: "", isSeparator: true),
            WindowMenuEntry(title: "Move All to DELL S2721HGF (2)")
        ]
        let parsedIDE = MacDeckManager.extractWindowItemsFromMenuItems(ideMenu)
        XCTAssertEqual(parsedIDE, [
            ParsedWindowMenuItem(title: "jync — launch.json", isMinimized: false, isActive: true),
            ParsedWindowMenuItem(title: "teef — Dockerfile", isMinimized: true, isActive: false)
        ])
        XCTAssertEqual(
            MacDeckManager.extractWindowTitlesFromMenuItems(ideMenu),
            ["jync — launch.json", "teef — Dockerfile"]
        )

        // Title matching across Chrome suffixes & ellipsis truncation
        XCTAssertTrue(MacDeckManager.windowTitlesMatch(
            "(21) GTA 6 First Major Update - YouTube - Audio playing - Google Chrome - Ashim",
            "(21) GTA 6 First Major Update - YouTube"
        ))
        XCTAssertTrue(MacDeckManager.windowTitlesMatch(
            "(21) GTA 6 First Major Update - All Big Changes - YouTube",
            "(21) GTA 6 First Major…YouTube"
        ))
        XCTAssertFalse(MacDeckManager.windowTitlesMatch("jync — launch.json", "teef — Dockerfile"))
    }

    func testMacDisplayProtocolRoundTrip() throws {
        let req = MacDisplayStartRequest(mode: .mirror, displayIndex: 2, width: 1920, height: 1080, fps: 60, bitrate: 8_000_000)
        let reqData = try JSONEncoder().encode(req)
        let decodedReq = try JSONDecoder().decode(MacDisplayStartRequest.self, from: reqData)
        XCTAssertEqual(decodedReq, req)

        let state = MacDisplayStateEvent(
            active: true,
            mode: .extend,
            activeDisplayIndex: 3,
            width: 1600,
            height: 720,
            fps: 60,
            permissionGranted: true,
            displays: [
                MacDisplayInfo(index: 1, displayId: 1, name: "Built-in", width: 1920, height: 1080),
                MacDisplayInfo(index: 2, displayId: 2, name: "DELL", width: 1920, height: 1080)
            ]
        )
        let stateData = try JSONEncoder().encode(state)
        let decodedState = try JSONDecoder().decode(MacDisplayStateEvent.self, from: stateData)
        XCTAssertEqual(decodedState, state)

        let touch = MacDisplayTouchEvent(action: .rightClick, normX: 0.42, normY: 0.73)
        let encodedTouch = touch.encode()
        XCTAssertEqual(encodedTouch.count, 10)
        let decodedTouch = MacDisplayTouchEvent.decode(from: encodedTouch)
        XCTAssertEqual(decodedTouch?.action, .rightClick)
        XCTAssertEqual(decodedTouch?.normX ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(decodedTouch?.normY ?? -1, 0.73, accuracy: 0.0001)
        XCTAssertEqual(ChannelID.macDisplayVideo.rawValue, 0x06)
        XCTAssertEqual(ControlOpcode.macDisplayStart.rawValue, 0x50)
        XCTAssertEqual(InputOpcode.macDisplayTouch.rawValue, 0x16)
    }
}
