// trackpadflip — rotate an external Magic Trackpad 180° so it can be used upside down.
//
// This drives the same private API BetterTouchTool uses for its
// "mirror trackpad orientation for upside-down usage" option:
//
//     mov  w1, #0x2                        ; 2 = rotated 180°
//     bl   _MTDeviceSetSurfaceOrientation
//
// The orientation is driver-level global state, so it survives this process
// exiting. It does get cleared on some device/driver events, which is what
// watch mode is for.
//
// The tool is deliberately stateless: it writes no preferences, no cache and no
// logs. The only thing it leaves behind is its own executable.

import Foundation
import IOKit
import AppKit
import ServiceManagement

// MARK: - MultitouchSupport private API

typealias MTDeviceRef = UnsafeRawPointer

/// Orientation values accepted by MTDeviceSetSurfaceOrientation. Only 0 and 2 do
/// anything — both confirmed from BetterTouchTool's machine code. 1 and 3 look
/// like they should be 90°/270° quarter-turns, but the driver ignores them.
enum Orientation: Int32 {
    case normal = 0
    case rotated180 = 2

    var label: String {
        switch self {
        case .normal: return "normal (0°)"
        case .rotated180: return "rotated 180° (upside down)"
        }
    }
}

struct MultitouchError: Error, CustomStringConvertible {
    let description: String
}

/// Symbols resolved at runtime rather than link time: if a future macOS drops
/// one of these, we want a clear message instead of a dyld load failure.
struct MultitouchAPI {
    typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    typealias IsBuiltInFn = @convention(c) (MTDeviceRef) -> Bool
    typealias GetFamilyIDFn = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>) -> Int32
    typealias GetDeviceIDFn = @convention(c) (MTDeviceRef, UnsafeMutablePointer<UInt64>) -> Int32
    typealias SetSurfaceOrientationFn = @convention(c) (MTDeviceRef, Int32) -> Void

    let createList: CreateListFn
    let isBuiltIn: IsBuiltInFn
    let getFamilyID: GetFamilyIDFn
    let getDeviceID: GetDeviceIDFn
    let setSurfaceOrientation: SetSurfaceOrientationFn

    static let frameworkPath =
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    init() throws {
        guard let handle = dlopen(Self.frameworkPath, RTLD_LAZY) else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown error"
            throw MultitouchError(
                description: "could not load MultitouchSupport.framework: \(reason)")
        }

        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let sym = dlsym(handle, name) else {
                throw MultitouchError(
                    description: "\(name) is missing from MultitouchSupport.framework "
                        + "— this macOS version is no longer compatible with trackpadflip")
            }
            return unsafeBitCast(sym, to: type)
        }

        createList = try symbol("MTDeviceCreateList", as: CreateListFn.self)
        isBuiltIn = try symbol("MTDeviceIsBuiltIn", as: IsBuiltInFn.self)
        getFamilyID = try symbol("MTDeviceGetFamilyID", as: GetFamilyIDFn.self)
        getDeviceID = try symbol("MTDeviceGetDeviceID", as: GetDeviceIDFn.self)
        setSurfaceOrientation = try symbol(
            "MTDeviceSetSurfaceOrientation", as: SetSurfaceOrientationFn.self)
    }
}

struct Device {
    let ref: MTDeviceRef
    let builtIn: Bool
    let deviceID: UInt64?
    let familyID: Int32?

    var describedID: String { deviceID.map(String.init) ?? "unknown" }
    var describedFamily: String { familyID.map(String.init) ?? "unknown" }
}

extension MultitouchAPI {
    /// Enumerate every multitouch device the system knows about.
    ///
    /// The returned CFArray follows the Create rule, but we deliberately take it
    /// unretained and let it leak: releasing it would crash if the real ownership
    /// convention differs, and the array is a handful of bytes per call.
    func devices() -> [Device] {
        guard let list = createList()?.takeUnretainedValue() else { return [] }

        return (0..<CFArrayGetCount(list)).compactMap { index in
            guard let ref = CFArrayGetValueAtIndex(list, index) else { return nil }
            let device = MTDeviceRef(ref)

            var rawDeviceID: UInt64 = 0
            let deviceID = getDeviceID(device, &rawDeviceID) == 0 ? rawDeviceID : nil

            var rawFamilyID: Int32 = 0
            let familyID = getFamilyID(device, &rawFamilyID) == 0 ? rawFamilyID : nil

            return Device(
                ref: device, builtIn: isBuiltIn(device),
                deviceID: deviceID, familyID: familyID)
        }
    }

    /// Devices the current invocation should act on.
    func targets(includeBuiltIn: Bool, deviceID: UInt64?) -> [Device] {
        devices().filter { device in
            if let wanted = deviceID { return device.deviceID == wanted }
            return includeBuiltIn || !device.builtIn
        }
    }
}

// MARK: - Output

/// Launched by LaunchServices as a login item there is no argument list and no
/// terminal, so an argument-less run without a tty means "be the watcher".
let launchedAsLoginItem =
    CommandLine.arguments.count == 1 && isatty(STDOUT_FILENO) == 0

var startedAsDaemon =
    launchedAsLoginItem || CommandLine.arguments.dropFirst().contains("watch")
var verbose = false

func log(_ message: String) {
    if startedAsDaemon {
        let stamp = ISO8601DateFormatter().string(from: Date())
        print("\(stamp) \(message)")
        fflush(stdout)
    } else {
        print(message)
    }
}

func debug(_ message: String) {
    guard verbose else { return }
    log(message)
}

// MARK: - Applying

/// `announce: false` keeps the periodic re-applies in watch mode from printing a
/// line a minute forever.
@discardableResult
func apply(
    _ orientation: Orientation, api: MultitouchAPI, includeBuiltIn: Bool, deviceID: UInt64?,
    announce: Bool = true
) -> Int {
    let targets = api.targets(includeBuiltIn: includeBuiltIn, deviceID: deviceID)

    guard !targets.isEmpty else {
        if announce {
            log("no matching trackpad found — is the Magic Trackpad connected?")
        } else {
            debug("no matching trackpad found")
        }
        return 0
    }

    for device in targets {
        api.setSurfaceOrientation(device.ref, orientation.rawValue)
        debug("set orientation \(orientation.rawValue) on device \(device.describedID)")
    }

    if announce {
        let plural = targets.count == 1 ? "device" : "devices"
        log("\(orientation.label) — applied to \(targets.count) \(plural)")
    }
    return targets.count
}

// MARK: - Watch mode

/// Re-applies the rotation whenever something could have cleared it: a trackpad
/// (re)connecting, waking from sleep, or a periodic safety net. Also reports
/// disconnects, so a run of the log shows both halves of a reconnect.
final class Watcher {
    private let api: MultitouchAPI
    /// What the trackpad should currently be set to. Held in memory only, so it
    /// starts flipped again at every login — there is no state file by design.
    private var orientation: Orientation
    private let includeBuiltIn: Bool
    private let deviceID: UInt64?
    private let interval: TimeInterval
    private var notifyPort: IONotificationPortRef?
    private var arrivals: io_iterator_t = 0
    private var departures: io_iterator_t = 0
    private var pending: DispatchWorkItem?
    private var delegate: AppDelegate?

    init(
        api: MultitouchAPI, orientation: Orientation, includeBuiltIn: Bool, deviceID: UInt64?,
        interval: TimeInterval
    ) {
        self.api = api
        self.orientation = orientation
        self.includeBuiltIn = includeBuiltIn
        self.deviceID = deviceID
        self.interval = interval
    }

    func run() {
        reapply(reason: "startup")
        observeDeviceChanges()
        observeWake()
        if interval > 0 { startHeartbeat() }

        log("watching for trackpad reconnects and wake events")

        // An NSApplication rather than a bare CFRunLoopRun, so that clicking
        // TrackpadFlip in Finder or Launchpad while this instance is already
        // running delivers a re-open event we can turn into a toggle. macOS
        // won't start a second copy of the app, so the running one has to
        // answer. The IOKit source and timers live on the same main run loop.
        let app = NSApplication.shared
        delegate = AppDelegate(watcher: self)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    /// Flip between rotated and normal, and make it stick: the new value is what
    /// gets re-applied on the next reconnect or wake.
    func toggle() {
        orientation = orientation == .normal ? .rotated180 : .normal
        log("toggled — now \(orientation.label)")
        apply(orientation, api: api, includeBuiltIn: includeBuiltIn, deviceID: deviceID)
    }

    /// The IOKit service is published slightly before MTDeviceCreateList returns
    /// a usable ref, so settle briefly and coalesce bursts of events.
    private func reapplySoon(reason: String, after delay: TimeInterval = 1.0) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reapply(reason: reason) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reapply(reason: String, announce: Bool = true) {
        debug("\(reason): re-applying")
        apply(
            orientation, api: api, includeBuiltIn: includeBuiltIn, deviceID: deviceID,
            announce: announce)
    }

    private func observeDeviceChanges() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            log("warning: could not create IOKit notification port; reconnects won't be detected")
            return
        }
        notifyPort = port
        CFRunLoopAddSource(
            CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue(),
            .defaultMode)

        let context = Unmanaged.passUnretained(self).toOpaque()
        // One callback for both notifications; `handle` tells them apart by iterator.
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            guard let refcon else { return }
            let watcher = Unmanaged<Watcher>.fromOpaque(refcon).takeUnretainedValue()
            watcher.handle(iterator)
        }

        // A fresh matching dictionary per call: IOServiceAddMatchingNotification
        // consumes a reference to the one it is given.
        let arrived = IOServiceAddMatchingNotification(
            port, kIOMatchedNotification, IOServiceMatching("AppleMultitouchDevice"),
            callback, context, &arrivals)
        let left = IOServiceAddMatchingNotification(
            port, kIOTerminatedNotification, IOServiceMatching("AppleMultitouchDevice"),
            callback, context, &departures)

        // Arming requires draining the first pass, which reports existing state.
        // Do this only after both iterators are set, so `handle` can tell them apart.
        if arrived == KERN_SUCCESS {
            handle(arrivals, initial: true)
        } else {
            log("warning: could not observe trackpad connects (\(arrived))")
        }

        if left == KERN_SUCCESS {
            handle(departures, initial: true)
        } else {
            log("warning: could not observe trackpad disconnects (\(left))")
        }
    }

    /// The iterator must be emptied or IOKit stops delivering notifications.
    private func handle(_ iterator: io_iterator_t, initial: Bool = false) {
        let departed = iterator == departures
        var names: [String] = []
        var found = false

        while case let service = IOIteratorNext(iterator), service != 0 {
            found = true
            if let name = productName(service) { names.append(name) }
            IOObjectRelease(service)
        }

        guard found, !initial else { return }
        let described = names.isEmpty ? "multitouch device" : names.joined(separator: ", ")

        if departed {
            log("\(described) disconnected")
        } else {
            log("\(described) connected")
            reapplySoon(reason: "trackpad connected")
        }
    }

    /// Readable in a termination notification too — the entry outlives the device.
    private func productName(_ service: io_service_t) -> String? {
        IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    private func observeWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reapplySoon(reason: "woke from sleep", after: 2.0)
        }
    }

    private func startHeartbeat() {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.reapply(reason: "heartbeat", announce: false)
        }
    }
}

/// Clicking the app in Finder, Launchpad or Spotlight while the watcher is
/// already running arrives here as a re-open, which we treat as "flip it".
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let watcher: Watcher

    init(watcher: Watcher) {
        self.watcher = watcher
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        watcher.toggle()
        return true
    }
}

// MARK: - Login item

/// Registering TrackpadFlip.app itself as a login item is what gets the entry in
/// Settings shown with its name and icon. macOS files a hand-installed
/// LaunchAgent plist as a "legacy agent" parented to "Unknown Developer" and
/// draws it as an anonymous exec box; only an app-type record carries an icon.
///
/// This registers the app (SMAppService.mainApp), not an agent. The agent variant
/// registers fine but never runs: launchd puts a lightweight code requirement on
/// those jobs that an ad-hoc signature cannot satisfy, and every spawn dies with
/// EX_CONFIG. A login-item app is opened by LaunchServices instead, so it has no
/// such requirement to fail.
enum LoginItem {
    static var service: SMAppService { SMAppService.mainApp }

    static var runningFromBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "not registered"
        case .enabled: return "enabled"
        case .requiresApproval: return "needs approval in Settings > General > Login Items"
        case .notFound: return "not found"
        @unknown default: return "unknown status"
        }
    }
}

// MARK: - CLI

let usage = """
    trackpadflip — use a Magic Trackpad upside down

    USAGE:
      trackpadflip <command> [options]

    COMMANDS:
      on              rotate 180° (the upside-down setting)
      off             restore normal orientation
      list            list multitouch devices
      watch           print trackpad events and keep the rotation applied
      register        run watch at login, as TrackpadFlip.app
      unregister      stop running at login

    OPTIONS:
      --all               include the built-in trackpad (default: external only)
      --device-id <id>    act on one specific device (see `list`)
      --interval <sec>    watch: periodic re-apply, in seconds (default 0, off)
      --verbose           print more detail
      --help              this message

    Clicking TrackpadFlip.app while it is running toggles the rotation.

    Stores nothing: no preferences, no state, no logs.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("trackpadflip: \(message)\n".utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var includeBuiltIn = false
var explicitDeviceID: UInt64?
var heartbeat: TimeInterval = 0
var command: String?

var index = 0
while index < arguments.count {
    let argument = arguments[index]
    switch argument {
    case "--all":
        includeBuiltIn = true
    case "--verbose", "-v":
        verbose = true
    case "--help", "-h":
        print(usage)
        exit(0)
    case "--device-id":
        index += 1
        guard index < arguments.count, let value = UInt64(arguments[index]) else {
            fail("--device-id needs a numeric device id")
        }
        explicitDeviceID = value
    case "--interval":
        index += 1
        guard index < arguments.count, let value = TimeInterval(arguments[index]), value >= 0 else {
            fail("--interval needs a non-negative number of seconds")
        }
        heartbeat = value
    default:
        if argument.hasPrefix("-") { fail("unknown option \(argument)") }
        guard command == nil else { fail("unexpected argument \(argument)") }
        command = argument
    }
    index += 1
}

let api: MultitouchAPI
do {
    api = try MultitouchAPI()
} catch let error as MultitouchError {
    fail(error.description)
} catch {
    fail(error.localizedDescription)
}

switch command ?? (launchedAsLoginItem ? "watch" : nil) {
case "watch":
    Watcher(
        api: api, orientation: .rotated180, includeBuiltIn: includeBuiltIn,
        deviceID: explicitDeviceID, interval: heartbeat
    ).run()

case "on":
    apply(.rotated180, api: api, includeBuiltIn: includeBuiltIn, deviceID: explicitDeviceID)

case "off":
    apply(.normal, api: api, includeBuiltIn: includeBuiltIn, deviceID: explicitDeviceID)

case "register":
    guard LoginItem.runningFromBundle else {
        fail("register only works from inside TrackpadFlip.app — run `make install` first")
    }
    do {
        try LoginItem.service.register()
        print("login item: \(LoginItem.describe(LoginItem.service.status))")
    } catch {
        fail("could not register the login item: \(error.localizedDescription)")
    }

case "unregister":
    guard LoginItem.runningFromBundle else {
        fail("unregister only works from inside TrackpadFlip.app")
    }
    do {
        try LoginItem.service.unregister()
        print("login item removed")
    } catch {
        fail("could not remove the login item: \(error.localizedDescription)")
    }

case "list":
    let devices = api.devices()
    if devices.isEmpty { print("no multitouch devices found") }
    for device in devices {
        let kind = device.builtIn ? "built-in" : "external"
        print(
            "device \(device.describedID)  family \(device.describedFamily)  \(kind)"
                + (device.builtIn ? "" : "  <- target"))
    }

case let other?:
    fail("unknown command '\(other)' — run trackpadflip --help")

case nil:
    print(usage)
    exit(1)
}
