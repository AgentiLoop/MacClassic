import AppKit
import Testing
@testable import Classic

/// AppKit does not dispatch a key's release while Command is down. The guest must still
/// get it: otherwise the letter of every Command shortcut stays held in the guest, whose
/// keyboard takes no second press of a held key, so the same shortcut does nothing the
/// next time.
///
/// The window here is never shown and never the key window, so the application
/// dispatches no key event to it at all: every release counted below came through the
/// view's own monitor.
@MainActor @Test func keyReleasedWhileCommandIsDownReachesTheGuest() throws {
    let app = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 48),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = PixelView()
    window.contentView = view
    window.makeFirstResponder(view)
    var keys: [String] = []
    view.onKey = { code, down in keys.append("\(code) \(down ? "down" : "up")") }
    func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, code: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, characters: "o",
                                      charactersIgnoringModifiers: "o", isARepeat: false, keyCode: code))
    }

    // Command-O with the letter released first, as people type it; then once more.
    for _ in 0..<2 {
        #expect(view.performKeyEquivalent(with: try event(.keyDown, .command, code: 31)))
        app.sendEvent(try event(.keyUp, .command, code: 31))
    }
    #expect(keys == ["31 down", "31 up", "31 down", "31 up"])

    // A release without Command is the application's to dispatch: not sent twice.
    keys = []
    app.sendEvent(try event(.keyUp, [], code: 31))
    app.sendEvent(try event(.keyUp, .shift, code: 31))
    #expect(keys.isEmpty)

    // Nor one for another window, or while something else in this window has the keys.
    let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 48),
                         styleMask: [.titled], backing: .buffered, defer: false)
    other.isReleasedWhenClosed = false
    let elsewhere = try #require(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: other.windowNumber, context: nil,
        characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))
    app.sendEvent(elsewhere)
    window.makeFirstResponder(nil)
    app.sendEvent(try event(.keyUp, .command, code: 31))
    #expect(keys.isEmpty)

    // A view that is no longer in a window hears nothing more.
    window.makeFirstResponder(view)
    window.contentView = NSView()
    app.sendEvent(try event(.keyUp, .command, code: 31))
    #expect(keys.isEmpty)
}
