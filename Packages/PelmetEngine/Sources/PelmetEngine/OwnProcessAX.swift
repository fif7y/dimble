// OwnProcessAX.swift
// Reads an AX attribute from any thread, our own process's elements included.
//
// For another app, an AX read is a message that app answers on its main
// thread. For our own, HIServices skips the message and calls AppKit in
// process, on the calling thread. MenuBarAgent's tree nests every app that has
// a status item, Dimble too, so a background walk of the bar reaches our own
// elements and runs AppKit off the main thread. It crashed in `objc_msgSend`
// under `-[NSApplication _accessibilityValueForAttribute:clientError:]` about
// 2 s after a launch, while AppKit was still building windows (2026-11-05).

import ApplicationServices
import Foundation

/// `AXUIElementCopyAttributeValue` for code that can run off the main thread:
/// an element of our own process is read on the main thread, which waits for
/// it to come free. Anything else reads where it is, as a remote read may
/// block on a busy app.
@discardableResult
public func axCopyAttribute(_ element: AXUIElement, _ name: CFString, _ value: inout CFTypeRef?) -> AXError {
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    guard pid == getpid(), !Thread.isMainThread else {
        return AXUIElementCopyAttributeValue(element, name, &value)
    }
    // This thread waits, so nothing else touches these while main has them.
    nonisolated(unsafe) let own = element
    nonisolated(unsafe) let attribute = name
    nonisolated(unsafe) var read: CFTypeRef?
    let error = DispatchQueue.main.sync { AXUIElementCopyAttributeValue(own, attribute, &read) }
    value = read
    return error
}

/// Several attributes of one element in one request, nil for each it doesn't
/// have. MenuBarAgent answers between the frames it draws: with a Live
/// Activity moving on three displays a request can wait a whole frame, and a
/// walk asked for one attribute at a time made about 600 of them (1.3 s a
/// walk against 0.6 s this way, measured 2026-12-24). Same thread rule as
/// `axCopyAttribute`.
public func axCopyAttributes(_ element: AXUIElement, _ names: [String]) -> [CFTypeRef?] {
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    nonisolated(unsafe) let target = element
    nonisolated(unsafe) var read: CFArray?
    let copy = { @Sendable in AXUIElementCopyMultipleAttributeValues(target, names as CFArray, [], &read) }
    let error = pid == getpid() && !Thread.isMainThread ? DispatchQueue.main.sync(execute: copy) : copy()
    guard error == .success, let values = read as? [CFTypeRef], values.count == names.count else { return names.map { _ in nil } }
    // An attribute the element lacks comes back as an error value (or null) in its place.
    return values.map { value in
        let type = CFGetTypeID(value)
        return type == CFNullGetTypeID() || type == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == .axError ? nil : value
    }
}
