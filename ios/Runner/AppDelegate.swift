import UIKit
import WidgetKit
import Flutter
import ActivityKit
import BackgroundTasks
import FileProvider
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // No scene is connected yet at this point, and the scene delegate is
        // `FlutterSceneDelegate` (see UIApplicationSceneManifest), so there is
        // no subclass of ours to hook. Observing is what gets a UIWindowScene to
        // work with. Both fire again on every foreground, and both calls are
        // idempotent.
        NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            DynamicIslandBrand.shared.install(in: scene)
            WindowControls.shared.install(in: scene)
            PrivacyBlur.shared.hideIfUnlocked()
            Self.migrateLegacyAlternateIconIfNeeded()
        }

        // `willDeactivate` and not `didEnterBackground`: the switcher snapshot
        // is taken between the two, and by the latter it is already on file.
        // The cost is that a pulled-down notification centre or a system alert
        // also blurs for as long as it is up.
        NotificationCenter.default.addObserver(
            forName: UIScene.willDeactivateNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            PrivacyBlur.shared.show(in: scene)
        }

        // Subscribed at launch because delivery is on the system's schedule:
        // a payload for a crash arrives some time after the launch following
        // it, and a subscriber registered later simply misses that window.
        if #available(iOS 14.0, *) {
            CrashDiagnostics.shared.start()
        }

        // flutter_local_notifications answers through the app delegate, which
        // `FlutterAppDelegate` forwards to its plugins: without this, a
        // notification shown while the app is in front is not presented, and a
        // tap on one is not reported.
        UNUserNotificationCenter.current().delegate = self

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    // Single source of truth mapping Dart icon ids to iOS asset catalog names.
    private static let alternateIconMap: [(id: String, name: String)] = [
        ("pride", "AppIconPride"),
        ("berry", "AppIconBerry"),
        ("snow", "AppIconSnow"),
    ]
    private static let defaultIconId = "clean"
    private static let maxLegacyIconMigrationAttempts = 3
    private static var legacyIconMigrationAttempts = 0
    private static var legacyIconMigrationInFlight = false
    private static var legacyIconMigrationDone = false
    private static var pendingSetAppIconCount = 0
    private static var userTouchedAppIcon = false

    private static func migrateLegacyAlternateIconIfNeeded() {
        guard !legacyIconMigrationDone,
              !legacyIconMigrationInFlight,
              pendingSetAppIconCount == 0,
              !userTouchedAppIcon,
              legacyIconMigrationAttempts < maxLegacyIconMigrationAttempts
        else { return }
        let application = UIApplication.shared
        guard application.supportsAlternateIcons else {
            legacyIconMigrationDone = true
            return
        }
        guard let current = application.alternateIconName,
              !alternateIconMap.contains(where: { $0.name == current })
        else {
            legacyIconMigrationDone = true
            return
        }
        legacyIconMigrationInFlight = true
        legacyIconMigrationAttempts += 1
        // TODO(appearance): remove after installs using the old alternate icon have migrated.
        application.setAlternateIconName(nil) { error in
            DispatchQueue.main.async {
                legacyIconMigrationInFlight = false
                if let error = error {
                    NSLog("AppDelegate: failed to reset legacy alternate icon %@: %@", current, error.localizedDescription)
                } else {
                    legacyIconMigrationDone = true
                }
            }
        }
    }

    private static func appIconId(for alternateName: String?) -> String {
        guard let alternateName = alternateName else { return defaultIconId }
        return alternateIconMap.first(where: { $0.name == alternateName })?.id ?? alternateName
    }

    private static func alternateIconName(for id: String) -> (valid: Bool, name: String?) {
        if id == defaultIconId { return (true, nil) }
        if let entry = alternateIconMap.first(where: { $0.id == id }) {
            return (true, entry.name)
        }
        return (false, nil)
    }

    private static func localIpv4Cidrs() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var out: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = current.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0,
                  (flags & UInt32(IFF_RUNNING)) != 0,
                  (flags & UInt32(IFF_LOOPBACK)) == 0,
                  (flags & UInt32(IFF_POINTOPOINT)) == 0
            else { continue }
            guard let addrPtr = current.pointee.ifa_addr,
                  let maskPtr = current.pointee.ifa_netmask,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  maskPtr.pointee.sa_family == UInt8(AF_INET),
                  addrPtr.pointee.sa_len >= 8
            else { continue }
            var addr = in_addr()
            let addrRaw = UnsafeRawPointer(addrPtr)
            withUnsafeMutableBytes(of: &addr) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: addrRaw.advanced(by: 4), count: 4))
            }
            // Darwin truncates IPv4 ifa_netmask sa_len to the last non-zero byte (e.g. 5–7),
            // so read raw bytes within sa_len instead of rebinding to sockaddr_in.
            let maskLen = Int(maskPtr.pointee.sa_len)
            let maskRaw = UnsafeRawPointer(maskPtr)
            var mask: UInt32 = 0
            for i in 0..<4 {
                let offset = 4 + i
                let byte = offset < maskLen ? maskRaw.load(fromByteOffset: offset, as: UInt8.self) : 0
                mask = (mask << 8) | UInt32(byte)
            }
            let inverted = ~mask
            // Skip non-contiguous masks.
            guard (inverted & (inverted &+ 1)) == 0 else { continue }
            let prefix = mask.nonzeroBitCount
            guard (1...30).contains(prefix) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: buf)
            if ip.hasPrefix("0.") || ip.hasPrefix("127.") || ip.hasPrefix("169.254.") { continue }
            out.append("\(ip)/\(prefix)")
        }
        return out
    }

    /// Maps a local directory path under `<App Group>/File Provider Storage/files`
    /// to its `NSFileProviderItemIdentifier` (`files:/...`) and every ancestor
    /// up to `files:/`, checking both the lexical and symlink-resolved forms so
    /// aliased subdirectories and newly created parents also refresh in Files.
    private static func fileProviderFilesIdentifiers(for rawPath: String) -> [NSFileProviderItemIdentifier] {
        guard rawPath.hasPrefix("/"),
              let groupURL = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier: appGroupId
              )
        else { return [] }

        func normalize(_ url: URL) -> String {
            var p = url.standardizedFileURL.path
            if p.hasPrefix("/private/") { p = String(p.dropFirst("/private".count)) }
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        }

        let filesURL = groupURL
            .appendingPathComponent("File Provider Storage", isDirectory: true)
            .appendingPathComponent("files", isDirectory: true)
        let targetURL = URL(fileURLWithPath: rawPath)

        let pairs: [(base: String, target: String)] = [
            (normalize(filesURL), normalize(targetURL)),
            (
                normalize(filesURL.resolvingSymlinksInPath()),
                normalize(targetURL.resolvingSymlinksInPath())
            ),
        ]

        var seen = Set<String>()
        var ids: [NSFileProviderItemIdentifier] = []
        func append(_ raw: String) {
            if seen.insert(raw).inserted {
                ids.append(NSFileProviderItemIdentifier(raw))
            }
        }

        for (base, target) in pairs {
            if target == base {
                append("files:/")
                continue
            }
            guard target.hasPrefix(base + "/") else { continue }
            let parts = target.dropFirst(base.count + 1).split(separator: "/")
            for count in stride(from: parts.count, through: 1, by: -1) {
                let rel = parts.prefix(count).joined(separator: "/")
                append("files:/\(rel)")
            }
            append("files:/")
        }
        return ids
    }

    /// The `aps-environment` of the embedded provisioning profile.
    private static func apsEnvironment() -> String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              // A CMS envelope around a plist: the plist is the readable part.
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<plist"),
              let end = text.range(of: "</plist>", range: start.upperBound..<text.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let env = entitlements["aps-environment"] as? String
        else { return "production" }
        return env
    }

    /// A tap on a remote notification: answered, as nothing on the Dart side
    /// takes it yet. The plugin returns without calling the handler for any
    /// notification it did not post, as it does in `willPresent`.
    override func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.notification.request.trigger is UNPushNotificationTrigger {
            completionHandler()
            return
        }
        super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
    }

    /// A remote notification, homebase's, shown while the app is in front.
    ///
    /// flutter_local_notifications answers only the ones it posted, and never
    /// calls the handler for any other: a push arriving in front was dropped,
    /// neither shown nor kept in Notification Center.
    override func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.trigger is UNPushNotificationTrigger {
            completionHandler([.banner, .list, .sound])
            return
        }
        super.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        setupMethodChannels(binaryMessenger: engineBridge.applicationRegistrar.messenger())
    }

    private func setupMethodChannels(binaryMessenger: FlutterBinaryMessenger) {
        // Its own channel: `main_chan` has one handler and the Dart side has
        // already given it to the terminal service. This one only ever carries
        // a nudge -- the payload still leaves through `takeOpenedShare` or
        // `takeOpenedLink`.
        let shareChannel = FlutterMethodChannel(name: "tech.lolli.toolbox/incoming_share", binaryMessenger: binaryMessenger)
        // Captured strongly, and that is the whole of it: the channel is a
        // local, so nothing else holds one. Captured weakly it was deallocated
        // the moment this method returned, and every later nudge went to nil --
        // the payload still arrived and still sat there until an unrelated
        // resume raised it, which is exactly the bug this closure is for.
        // There is no cycle to break: the closure is owned by `IncomingShare`,
        // not by the channel.
        IncomingShare.onArrival = {
            // Already on the main thread, since every URL callback is; hopped
            // explicitly anyway, because a channel call from anywhere else is
            // undefined rather than merely late.
            DispatchQueue.main.async {
                shareChannel.invokeMethod("opened", arguments: nil)
            }
        }

        // Pushed on change, and readable once: the first layout can report
        // before Dart has set its handler, and a push nobody hears is lost.
        let windowControlsChannel = FlutterMethodChannel(name: "tech.lolli.toolbox/window_controls", binaryMessenger: binaryMessenger)
        WindowControls.shared.onChange = { state in
            windowControlsChannel.invokeMethod("changed", arguments: state)
        }
        windowControlsChannel.setMethodCallHandler({(call: FlutterMethodCall, result: @escaping FlutterResult) -> Void in
            switch call.method {
            case "state":
                result(WindowControls.shared.state)
            default:
                result(FlutterMethodNotImplemented)
            }
        })

        let homeWidgetChannel = FlutterMethodChannel(name: "tech.lolli.toolbox/home_widget", binaryMessenger: binaryMessenger)
        homeWidgetChannel.setMethodCallHandler({(call: FlutterMethodCall, result: @escaping FlutterResult) -> Void in
            switch call.method {
            case "update":
                if #available(iOS 14.0, *) {
                    // Every kind: there are two home widgets now, and which
                    // one is placed is not knowable from here.
                    WidgetCenter.shared.reloadAllTimelines()
                }
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        })

        // Sent synchronously from `sendAction`, so it is queued before the
        // text view's insert of the same paste.
        let textInputChannel = FlutterMethodChannel(name: "tech.lolli.toolbox/text_input", binaryMessenger: binaryMessenger)
        SBApplication.onPaste = { text in
            textInputChannel.invokeMethod("paste", arguments: text)
        }

        let mainChannel = FlutterMethodChannel(name: "tech.lolli.toolbox/main_chan", binaryMessenger: binaryMessenger)
        PortForwardBackgroundTask.setOnCancelled { done in
            mainChannel.invokeMethod("portForwardBgCancelled", arguments: nil) { _ in
                done()
            }
        }
        mainChannel.setMethodCallHandler({(call: FlutterMethodCall, result: @escaping FlutterResult) -> Void in
            switch call.method {
            case "updateHomeWidget":
                if #available(iOS 14.0, *) {
                    // Every kind: there are two home widgets now, and which
                    // one is placed is not knowable from here.
                    WidgetCenter.shared.reloadAllTimelines()
                }
                result(nil)
            // What MetricKit has reported since this was last asked. Cleared
            // by the read — the caller writes them into a log that persists,
            // and keeping a copy here would report the same crash forever.
            case "takeCrashDiagnostics":
                if #available(iOS 14.0, *) {
                    result(CrashDiagnostics.take())
                } else {
                    result(nil)
                }
            // Whether the system would let us put one up at all: refused per
            // app or device-wide in Settings, in which case `Activity.request`
            // fails and there is nothing in the failure to show a user. Cheap
            // and synchronous, unlike the two below.
            // Which APNs environment this build's tokens are for, from how it
            // was signed: a development profile says development; an App
            // Store or TestFlight build has no profile and is production.
            case "apsEnvironment":
                result(Self.apsEnvironment())
            case "liveActivityAvailable":
                if #available(iOS 16.2, *) {
                    result(ActivityAuthorizationInfo().areActivitiesEnabled)
                } else {
                    result(false)
                }
            // The two Live Activity cases below answer from inside the Task,
            // not after starting it. ActivityKit is what takes the time here,
            // and none of it may run on this thread; replying only once it is
            // done is also what keeps the Dart side's queue ordering these
            // calls.
            //
            // No `startLiveActivity`: `update` starts one when there is none,
            // which is the only way Dart has ever raised one. The case existed
            // with nothing on the other side of the channel to call it.
            case "updateLiveActivity":
                if #available(iOS 16.2, *), let payload = call.arguments as? String {
                    Task {
                        await LiveActivityManager.shared.update(json: payload)
                        result(nil)
                    }
                } else {
                    result(nil)
                }
            case "stopLiveActivity":
                if #available(iOS 16.2, *) {
                    Task {
                        await LiveActivityManager.shared.stop()
                        result(nil)
                    }
                } else {
                    result(nil)
                }
            case "setIslandBrandColors":
                if let args = call.arguments as? [String: Any],
                   let bg = args["bg"] as? Int,
                   let fg = args["fg"] as? Int {
                    DynamicIslandBrand.shared.setColors(background: bg, foreground: fg)
                }
                result(nil)
            // The Files app lists installed systems under `Linux/` (`ios/LinuxFiles`).
            case "linuxSystemsChanged":
                NSFileProviderManager.default.signalEnumerator(
                    for: NSFileProviderItemIdentifier("linux:")
                ) { _ in }
                result(nil)
            // Refreshes the unified `ServerBox` File Provider in the iOS Files app.
            // With a directory path argument, signals that `files:/...` container;
            // without one, refreshes `.rootContainer` and `files:/` after migration.
            case "fileProviderChanged":
                if let path = call.arguments as? String {
                    for id in Self.fileProviderFilesIdentifiers(for: path) {
                        NSFileProviderManager.default.signalEnumerator(for: id) { _ in }
                    }
                } else {
                    NSFileProviderManager.default.signalEnumerator(for: .rootContainer) { _ in }
                    NSFileProviderManager.default.signalEnumerator(
                        for: NSFileProviderItemIdentifier("files:/")
                    ) { _ in }
                }
                result(nil)
            // Whether something is in flight that suspension would cut off:
            // see [InFlightWork].
            case "setInFlightWork":
                InFlightWork.set(call.arguments as? Bool ?? false)
                result(nil)
            case "syncPortForwardBgTask":
                if let args = call.arguments as? [String: Any] {
                    let active = args["active"] as? Bool ?? false
                    let title = args["title"] as? String ?? ""
                    let subtitle = args["subtitle"] as? String ?? ""
                    let bytes = (args["transferredBytes"] as? NSNumber)?.int64Value ?? 0
                    PortForwardBackgroundTask.sync(
                        active: active,
                        title: title,
                        subtitle: subtitle,
                        transferredBytes: bytes
                    )
                }
                result(nil)
            case "setPrivacyBlur":
                PrivacyBlur.shared.isEnabled = call.arguments as? Bool ?? false
                result(nil)
            case "setPrivacyBlurLocked":
                PrivacyBlur.shared.setLocked(call.arguments as? Bool ?? false)
                result(nil)
            case "publishWidgetServers":
                guard let payload = call.arguments as? String else {
                    result(false)
                    return
                }
                result(WidgetPublisher.publish(payload))
            case "widgetTokenState":
                result(WidgetPublisher.tokenState())
            // A `.sbxsrv` the platform handed this app — see [IncomingShare]
            // and [SceneDelegate], which is where it is picked up.
            case "takeOpenedShare":
                result(IncomingShare.take())
            // A `serverbox://` link, held the same way.
            case "takeOpenedLink":
                result(IncomingShare.takeLink())
            case "getAppIcon":
                result(Self.appIconId(for: UIApplication.shared.alternateIconName))
            case "setAppIcon":
                guard let id = call.arguments as? String else {
                    result(FlutterError(code: "INVALID_ARGS", message: "Expected icon id String", details: nil))
                    return
                }
                let mapped = Self.alternateIconName(for: id)
                guard mapped.valid else {
                    result(FlutterError(code: "INVALID_ARGS", message: "Unknown app icon id: \(id)", details: nil))
                    return
                }
                guard UIApplication.shared.supportsAlternateIcons else {
                    result(FlutterError(code: "UNSUPPORTED", message: "Alternate app icons are not supported", details: nil))
                    return
                }
                if UIApplication.shared.alternateIconName == mapped.name {
                    Self.userTouchedAppIcon = true
                    result(nil)
                    return
                }
                Self.pendingSetAppIconCount += 1
                UIApplication.shared.setAlternateIconName(mapped.name) { error in
                    DispatchQueue.main.async {
                        Self.pendingSetAppIconCount = max(0, Self.pendingSetAppIconCount - 1)
                        if let error = error {
                            result(FlutterError(code: "APP_ICON", message: error.localizedDescription, details: nil))
                        } else {
                            Self.userTouchedAppIcon = true
                            result(nil)
                        }
                    }
                }
            case "localIpv4Cidrs":
                DispatchQueue.global(qos: .userInitiated).async {
                    let cidrs = Self.localIpv4Cidrs()
                    DispatchQueue.main.async { result(cidrs) }
                }
            default:
                result(FlutterMethodNotImplemented)
            }
        })
    }

    @available(iOS 16.2, *)
    private func stopLiveActivitySync() {
        // Waited for: the process may end as soon as the lifecycle callback
        // returns, and a task that was only started goes with it, leaving
        // "Connected" on the Lock Screen. Detached so it does not deadlock on
        // the main thread waiting here.
        let ended = DispatchSemaphore(value: 0)
        Task.detached {
            await LiveActivityManager.shared.stop()
            ended.signal()
        }
        _ = ended.wait(timeout: .now() + 2)
    }

    override func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        // UIScene apps use this callback when the user closes the app from the
        // app switcher. applicationWillTerminate is not reliable for that path.
        //
        // Deliberately no `super`. This is an optional UIApplicationDelegate
        // method and FlutterAppDelegate does not implement it, so forwarding
        // raises NSInvalidArgumentException and terminates the app. Checked
        // with `otool -oV Flutter`: the selector is in the protocol's name
        // table with no imp behind it.
        PortForwardBackgroundTask.shutdown()
        if #available(iOS 16.2, *) {
            stopLiveActivitySync()
        }
    }

    override func applicationWillTerminate(_ application: UIApplication) {
        PortForwardBackgroundTask.shutdown()
        if #available(iOS 16.2, *) {
            stopLiveActivitySync()
        }
        // This one FlutterAppDelegate does implement, and it is how registered
        // plugins hear that the app is going away.
        super.applicationWillTerminate(application)
    }
}

/// Background time for work running when the app leaves the foreground: a
/// file transfer, an Agent reply.
///
/// Without it the process is suspended at once, and the connection under the
/// work is often gone by the time it resumes. The system grants about half a
/// minute, not indefinitely: once it runs out the task is ended here, as the
/// expiration handler must, and the work is suspended with the app. Asked for
/// again when the app is back in the foreground, for the next time it leaves.
private enum InFlightWork {
    private static var task: UIBackgroundTaskIdentifier = .invalid
    private static var inFlight = false
    private static var foreground: NSObjectProtocol?

    static func set(_ inFlight: Bool) {
        self.inFlight = inFlight
        guard inFlight else {
            end(task)
            return
        }
        if foreground == nil {
            foreground = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { _ in begin() }
        }
        begin()
    }

    private static func begin() {
        guard inFlight, task == .invalid else { return }
        // The handler ends the task it was registered for, never whichever
        // one is current when it runs: an expiry still queued when Dart turns
        // the work off and on again would otherwise end the new task.
        var id = UIBackgroundTaskIdentifier.invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "InFlightWork") {
            end(id)
        }
        task = id
    }

    private static func end(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        if task == id { task = .invalid }
    }
}

/// Extends background execution for active port forwards on iOS 26+ via
/// `BGContinuedProcessingTask`, showing system progress and cancel UI while
/// traffic flows. On iOS < 26 or if submission is declined, [InFlightWork]
/// remains active as the fallback.
///
/// All task state transitions, progress updates, and completion calls are
/// serialized on a single dedicated [DispatchQueue] so launch, channel syncs,
/// expiration, and cancellation can never race or double-complete a task.
private enum PortForwardBackgroundTask {
    private static let queue = DispatchQueue(label: "tech.lolli.toolbox.port-forward-bg")
    private static var onCancelled: ((@escaping () -> Void) -> Void)?

    private static var desiredActive = false
    private static var latestTitle = ""
    private static var latestSubtitle = ""
    private static var latestBytes: Int64 = 0
    private static var activeObserver: NSObjectProtocol?

    #if compiler(>=6.2)
    private static var registeredIdentifier: String?
    private static var submitInFlight = false
    private static var submitGeneration: UInt64 = 0
    private static var attemptedInForeground = false
    private static var activeTaskObj: AnyObject?
    private static var taskBaseBytes: Int64 = 0
    private static var lastReportedTitle = ""
    private static var lastReportedSubtitle = ""
    #endif

    static func setOnCancelled(_ handler: @escaping (@escaping () -> Void) -> Void) {
        queue.async {
            onCancelled = handler
        }
    }

    static func sync(
        active: Bool,
        title: String,
        subtitle: String,
        transferredBytes: Int64
    ) {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *) else { return }
        ensureActiveObserver()
        let isForegroundActive = UIApplication.shared.applicationState == .active
        let normalizedTitle = title.isEmpty ? "Port Forward" : title
        let clampedBytes = max(0, transferredBytes)

        queue.async {
            let becameActive = active && !desiredActive
            desiredActive = active
            latestTitle = normalizedTitle
            latestSubtitle = subtitle
            latestBytes = clampedBytes

            if !active {
                attemptedInForeground = false
                submitInFlight = false
                submitGeneration &+= 1
                if let id = registeredIdentifier {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
                }
                if let task = activeTaskObj as? BGContinuedProcessingTask {
                    settleOnQueue(task, success: true, userCancelled: false)
                }
                return
            }

            if let running = activeTaskObj as? BGContinuedProcessingTask {
                applyProgressAndCopyOnQueue(to: running)
                return
            }

            // Only submit on the inactive->active transition (or when returning
            // to foreground via `didBecomeActiveNotification`), never on every
            // 1s byte-progress refresh after a prior submission failed.
            if becameActive {
                attemptedInForeground = false
            }
            if isForegroundActive && !submitInFlight && !attemptedInForeground {
                submitOnQueue()
            }
        }
        #endif
    }

    static func shutdown() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *) else { return }
        queue.sync {
            desiredActive = false
            attemptedInForeground = false
            submitInFlight = false
            submitGeneration &+= 1
            if let id = registeredIdentifier {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            }
            if let task = activeTaskObj as? BGContinuedProcessingTask {
                settleOnQueue(task, success: false, userCancelled: false)
            }
        }
        #endif
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private static func ensureActiveObserver() {
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            guard UIApplication.shared.applicationState == .active else { return }
            queue.async {
                attemptedInForeground = false
                if desiredActive, activeTaskObj == nil, !submitInFlight {
                    submitOnQueue()
                }
            }
        }
    }

    @available(iOS 26.0, *)
    private static func ensureRegisteredOnQueue() -> String? {
        if let existing = registeredIdentifier {
            return existing
        }
        guard let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty else {
            return nil
        }
        // Single concrete identifier matching `$(PRODUCT_BUNDLE_IDENTIFIER).portForward.*`
        // registered once for the process lifetime so repeated sessions never
        // accumulate orphaned launch handlers in `BGTaskScheduler`.
        let identifier = "\(bundleId).portForward.active"
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: queue
        ) { task in
            handleLaunchOnQueue(task: task)
        }
        guard registered else {
            NSLog("PortForwardBackgroundTask: failed to register %@", identifier)
            return nil
        }
        registeredIdentifier = identifier
        return identifier
    }

    @available(iOS 26.0, *)
    private static func submitOnQueue() {
        guard desiredActive, activeTaskObj == nil, !submitInFlight else { return }
        attemptedInForeground = true
        guard let identifier = ensureRegisteredOnQueue() else { return }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: latestTitle.isEmpty ? "Port Forward" : latestTitle,
            subtitle: latestSubtitle
        )
        request.strategy = .fail
        request.requiredResources = []
        submitInFlight = true
        submitGeneration &+= 1
        let gen = submitGeneration

        if #available(iOS 27.0, *) {
            BGTaskScheduler.shared.submitTaskRequest(request) { error in
                queue.async {
                    if submitGeneration == gen {
                        submitInFlight = false
                    }
                    if let error = error {
                        NSLog("PortForwardBackgroundTask: submit failed (%@): %@", identifier, error.localizedDescription)
                    }
                }
            }
        } else {
            do {
                try BGTaskScheduler.shared.submit(request)
                if submitGeneration == gen {
                    submitInFlight = false
                }
            } catch {
                if submitGeneration == gen {
                    submitInFlight = false
                }
                NSLog("PortForwardBackgroundTask: submit failed (%@): %@", identifier, error.localizedDescription)
            }
        }
    }

    @available(iOS 26.0, *)
    private static func handleLaunchOnQueue(task: BGTask) {
        submitInFlight = false
        guard let continued = task as? BGContinuedProcessingTask else {
            task.setTaskCompleted(success: false)
            return
        }

        if !desiredActive {
            continued.setTaskCompleted(success: true)
            return
        }

        if let previous = activeTaskObj as? BGContinuedProcessingTask, previous !== continued {
            settleOnQueue(previous, success: true, userCancelled: false)
        }

        activeTaskObj = continued
        taskBaseBytes = latestBytes
        lastReportedTitle = continued.title
        lastReportedSubtitle = continued.subtitle

        continued.progress.totalUnitCount = 10_000
        continued.progress.completedUnitCount = 1

        continued.progress.cancellationHandler = {
            queue.async {
                settleOnQueue(continued, success: false, userCancelled: true)
            }
        }
        continued.expirationHandler = {
            queue.async {
                let userCancelled = continued.progress.isCancelled
                settleOnQueue(continued, success: false, userCancelled: userCancelled)
            }
        }

        if continued.progress.isCancelled {
            settleOnQueue(continued, success: false, userCancelled: true)
            return
        }

        applyProgressAndCopyOnQueue(to: continued)
    }

    @available(iOS 26.0, *)
    private static func applyProgressAndCopyOnQueue(to task: BGContinuedProcessingTask) {
        guard (activeTaskObj as? BGContinuedProcessingTask) === task else { return }

        // Smooth, strictly non-regressing logarithmic progress on a fixed
        // 10,000-unit scale relative to bytes transferred during this task.
        let deltaBytes = max(Int64(0), latestBytes - taskBaseBytes)
        let deltaKiB = Double(deltaBytes) / 1024.0
        let units = min(Int64(9_999), max(Int64(1), Int64(1.0 + 180.0 * log1p(deltaKiB))))
        let progress = task.progress
        if progress.totalUnitCount != 10_000 {
            progress.totalUnitCount = 10_000
        }
        if units > progress.completedUnitCount {
            progress.completedUnitCount = units
        }

        if latestTitle != lastReportedTitle || latestSubtitle != lastReportedSubtitle {
            lastReportedTitle = latestTitle
            lastReportedSubtitle = latestSubtitle
            task.updateTitle(latestTitle, subtitle: latestSubtitle)
        }
    }

    @available(iOS 26.0, *)
    private static func settleOnQueue(
        _ task: BGContinuedProcessingTask,
        success: Bool,
        userCancelled: Bool
    ) {
        guard (activeTaskObj as? BGContinuedProcessingTask) === task else { return }
        activeTaskObj = nil
        lastReportedTitle = ""
        lastReportedSubtitle = ""
        task.progress.cancellationHandler = nil
        if userCancelled {
            desiredActive = false
            attemptedInForeground = false
        }

        if success {
            let progress = task.progress
            if progress.totalUnitCount <= 0 {
                progress.totalUnitCount = 1
            }
            progress.completedUnitCount = progress.totalUnitCount
            task.setTaskCompleted(success: true)
            return
        }

        if userCancelled, let cancelHandler = onCancelled {
            // Deliver cancellation to Dart on the main thread before completing
            // the background task so listeners close before iOS suspends the
            // process, bounded by a short timeout to honor expiration deadlines.
            var completed = false
            let finish = {
                queue.async {
                    guard !completed else { return }
                    completed = true
                    task.setTaskCompleted(success: false)
                }
            }
            DispatchQueue.main.async {
                cancelHandler(finish)
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(300)) {
                guard !completed else { return }
                completed = true
                task.setTaskCompleted(success: false)
            }
        } else {
            task.setTaskCompleted(success: false)
        }
    }
    #endif
}

/// The app's `UIApplication`, for the one action it has to see first: paste.
///
/// The system edit menu's Paste and ⌘V reach Flutter's text view as
/// `insertText` of the clipboard, which Dart cannot tell from typing. The
/// terminal has to: a paste is sent bracketed, so a shell does not run its
/// lines as it receives them. Told here, before `super` delivers the action,
/// the message reaches Dart ahead of the insert it describes.
@objc(SBApplication)
final class SBApplication: UIApplication {
    static var onPaste: ((String) -> Void)?

    override func sendAction(_ action: Selector, to target: Any?, from sender: Any?, for event: UIEvent?) -> Bool {
        // Read in the paste the user asked for, as the text view's own read
        // is, so no permission prompt. The text is what lets Dart tell the
        // insert from an update that comes before it.
        if action == #selector(UIResponderStandardEditActions.paste(_:)),
           UIPasteboard.general.hasStrings,
           let text = UIPasteboard.general.string {
            SBApplication.onPaste?(text)
        }
        return super.sendAction(action, to: target, from: sender, for: event)
    }
}
