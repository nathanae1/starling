import BackgroundTasks
import Flutter
import Foundation
import UIKit

private let kBackgroundSyncIdentifier = "org.starlingsocial.starling.background_sync"
private let kBackgroundProcessingIdentifier = "org.starlingsocial.starling.background_processing"
private let kContinuedSyncIdentifierPrefix = "org.starlingsocial.starling.continued_sync."
private let kBackgroundChannelName = "org.starlingsocial.background_sync"

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var backgroundChannel: FlutterMethodChannel?

  /// Type-erased storage for `ContinuedProcessingCoordinator` (which requires
  /// `@available(iOS 26.0, *)`) so `AppDelegate` stays compatible with earlier
  /// deployment targets and older Xcode toolchains.
  private var continuedCoordinatorStorage: AnyObject?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    registerBackgroundTasks()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "QrScannerPlugin") {
      QrScannerPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MdnsPlugin") {
      MdnsPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WifiAwarePlugin") {
      WifiAwarePlugin.register(with: registrar)
    }
    // Flutter 3.x exposes the engine's binary messenger via the
    // `applicationRegistrar` on the implicit-engine bridge, not directly
    // on the bridge itself. (`engineBridge.binaryMessenger` was removed.)
    let messenger = engineBridge.applicationRegistrar.messenger()
    let channel = FlutterMethodChannel(
      name: kBackgroundChannelName,
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleBackgroundChannelCall(call, result: result)
    }
    backgroundChannel = channel
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    super.applicationDidEnterBackground(application)
    scheduleBackgroundTasks()
  }

  override func applicationWillResignActive(_ application: UIApplication) {
    super.applicationWillResignActive(application)
    // Plan 14 Phase D — pre-refresh the Tor consensus before iOS suspends
    // us, so the next BGProcessingTask wake finds a fresh phonebook on
    // disk and warm-bootstrap stays under the 10s budget. Fire-and-forget;
    // iOS gives ~5s of background time after this callback before
    // suspension.
    backgroundChannel?.invokeMethod("refreshTorDirectory", arguments: nil)
  }

  // MARK: - MethodChannel (Dart -> Native)

  private func handleBackgroundChannelCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "beginContinuedTask":
      guard let args = call.arguments as? [String: Any],
            let id = args["id"] as? String,
            let title = args["title"] as? String,
            let subtitle = args["subtitle"] as? String
      else {
        NSLog("[starling.bg] beginContinuedTask: invalid arguments")
        result(false)
        return
      }
      let totalUnits = (args["totalUnits"] as? NSNumber)?.int64Value ?? 1
      let strategy = (args["strategy"] as? String) ?? "fail"
      result(
        beginContinuedProcessingTask(
          id: id,
          title: title,
          subtitle: subtitle,
          totalUnits: totalUnits,
          strategy: strategy
        )
      )

    case "updateContinuedTaskProgress":
      guard let args = call.arguments as? [String: Any],
            let id = args["id"] as? String,
            let completedUnits = (args["completedUnits"] as? NSNumber)?.int64Value
      else {
        result(nil)
        return
      }
      let totalUnits = (args["totalUnits"] as? NSNumber)?.int64Value
      let title = args["title"] as? String
      let subtitle = args["subtitle"] as? String
      updateContinuedProcessingTask(
        id: id,
        completedUnits: completedUnits,
        totalUnits: totalUnits,
        title: title,
        subtitle: subtitle
      )
      result(nil)

    case "endContinuedTask":
      guard let args = call.arguments as? [String: Any],
            let id = args["id"] as? String
      else {
        result(nil)
        return
      }
      let success = (args["success"] as? Bool) ?? true
      endContinuedProcessingTask(id: id, success: success)
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - BGContinuedProcessingTask (iOS 26+)

  private func beginContinuedProcessingTask(
    id: String,
    title: String,
    subtitle: String,
    totalUnits: Int64,
    strategy: String
  ) -> Bool {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      return continuedCoordinator().beginTask(
        id: id,
        title: title,
        subtitle: subtitle,
        totalUnits: totalUnits,
        strategy: strategy
      )
    }
    #endif
    return false
  }

  private func updateContinuedProcessingTask(
    id: String,
    completedUnits: Int64,
    totalUnits: Int64?,
    title: String?,
    subtitle: String?
  ) {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      continuedCoordinator().updateProgress(
        id: id,
        completedUnits: completedUnits,
        totalUnits: totalUnits,
        title: title,
        subtitle: subtitle
      )
    }
    #endif
  }

  private func endContinuedProcessingTask(id: String, success: Bool) {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      continuedCoordinator().endTask(id: id, success: success)
    }
    #endif
  }

  #if compiler(>=6.2)
  @available(iOS 26.0, *)
  private func continuedCoordinator() -> ContinuedProcessingCoordinator {
    if let existing = continuedCoordinatorStorage as? ContinuedProcessingCoordinator {
      return existing
    }
    let created = ContinuedProcessingCoordinator(
      identifierPrefix: kContinuedSyncIdentifierPrefix,
      onExpired: { [weak self] id, done in
        DispatchQueue.main.async {
          guard let channel = self?.backgroundChannel else {
            done()
            return
          }
          channel.invokeMethod("continuedTaskExpired", arguments: ["id": id]) { _ in
            done()
          }
        }
      }
    )
    continuedCoordinatorStorage = created
    return created
  }
  #endif

  // MARK: - BGTaskScheduler

  private func registerBackgroundTasks() {
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: kBackgroundSyncIdentifier,
      using: nil
    ) { [weak self] task in
      self?.handleAppRefreshTask(task: task as! BGAppRefreshTask)
    }
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: kBackgroundProcessingIdentifier,
      using: nil
    ) { [weak self] task in
      self?.handleProcessingTask(task: task as! BGProcessingTask)
    }
  }

  private func scheduleBackgroundTasks() {
    // App refresh: ~30s budget, LAN-only sync.
    let refresh = BGAppRefreshTaskRequest(identifier: kBackgroundSyncIdentifier)
    refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    do {
      try BGTaskScheduler.shared.submit(refresh)
    } catch {
      NSLog("[starling.bg] failed to submit BGAppRefreshTask: \(error)")
    }

    // Processing: long window when plugged in + idle, Tor warm-bootstrap.
    let processing = BGProcessingTaskRequest(identifier: kBackgroundProcessingIdentifier)
    processing.requiresNetworkConnectivity = true
    processing.requiresExternalPower = true
    processing.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
    do {
      try BGTaskScheduler.shared.submit(processing)
    } catch {
      NSLog("[starling.bg] failed to submit BGProcessingTask: \(error)")
    }
  }

  private func handleAppRefreshTask(task: BGAppRefreshTask) {
    NSLog("[starling.bg] BGAppRefreshTask fired")
    // Re-submit next request first so a failure here doesn't break the
    // recurring schedule.
    scheduleAppRefresh()

    task.expirationHandler = {
      NSLog("[starling.bg] BGAppRefreshTask expiration handler — bailing")
      task.setTaskCompleted(success: false)
    }

    invokeDartBackgroundSync(allowTor: false) { success in
      task.setTaskCompleted(success: success)
    }
  }

  private func handleProcessingTask(task: BGProcessingTask) {
    NSLog("[starling.bg] BGProcessingTask fired")
    scheduleProcessing()

    task.expirationHandler = {
      NSLog("[starling.bg] BGProcessingTask expiration handler — bailing")
      task.setTaskCompleted(success: false)
    }

    invokeDartBackgroundSync(allowTor: true) { success in
      task.setTaskCompleted(success: success)
    }
  }

  private func scheduleAppRefresh() {
    let refresh = BGAppRefreshTaskRequest(identifier: kBackgroundSyncIdentifier)
    refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    try? BGTaskScheduler.shared.submit(refresh)
  }

  private func scheduleProcessing() {
    let processing = BGProcessingTaskRequest(identifier: kBackgroundProcessingIdentifier)
    processing.requiresNetworkConnectivity = true
    processing.requiresExternalPower = true
    processing.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
    try? BGTaskScheduler.shared.submit(processing)
  }

  private func invokeDartBackgroundSync(
    allowTor: Bool,
    completion: @escaping (Bool) -> Void
  ) {
    guard let channel = backgroundChannel else {
      NSLog("[starling.bg] backgroundChannel not available — Dart engine not initialised")
      completion(false)
      return
    }
    channel.invokeMethod("runBackgroundSync", arguments: ["allowTor": allowTor]) { result in
      if let error = result as? FlutterError {
        NSLog("[starling.bg] Dart sync error: \(error.message ?? "")")
        completion(false)
      } else if let success = result as? Bool {
        completion(success)
      } else {
        NSLog("[starling.bg] Dart sync returned unexpected result: \(String(describing: result))")
        completion(false)
      }
    }
  }
}

#if compiler(>=6.2)
/// Coordinates iOS 26 `BGContinuedProcessingTask` sessions requested from Dart.
///
/// Handles all native/Dart lifecycle races safely:
/// - Dart finishes *before* iOS invokes the launch handler: pending request is
///   cancelled via `BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:)`,
///   and any late launch completes immediately with the recorded `endSuccess`.
/// - Progress updates arriving before launch are buffered on the session and
///   applied as soon as the task attaches.
/// - Expiration or user cancellation from the system Live Activity notifies
///   Dart (`continuedTaskExpired`) so in-flight work stops cleanly, and ensures
///   `setTaskCompleted(success:)` is invoked at most once (with a short safety
///   deadline in case Dart does not respond in time).
@available(iOS 26.0, *)
private final class ContinuedProcessingCoordinator {
  private final class Session {
    let id: String
    let fullIdentifier: String
    var title: String
    var subtitle: String
    var totalUnits: Int64
    var completedUnits: Int64
    var task: BGContinuedProcessingTask?
    var ended: Bool = false
    var endSuccess: Bool = true
    var expired: Bool = false
    var taskCompleted: Bool = false

    init(
      id: String,
      fullIdentifier: String,
      title: String,
      subtitle: String,
      totalUnits: Int64
    ) {
      self.id = id
      self.fullIdentifier = fullIdentifier
      self.title = title
      self.subtitle = subtitle
      self.totalUnits = max(1, totalUnits)
      self.completedUnits = 0
    }
  }

  private let identifierPrefix: String
  private let onExpired: (_ id: String, _ done: @escaping () -> Void) -> Void
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "org.starlingsocial.starling.continued_tasks")
  private var sessions: [String: Session] = [:]

  init(
    identifierPrefix: String,
    onExpired: @escaping (_ id: String, _ done: @escaping () -> Void) -> Void
  ) {
    self.identifierPrefix = identifierPrefix
    self.onExpired = onExpired
  }

  func beginTask(
    id: String,
    title: String,
    subtitle: String,
    totalUnits: Int64,
    strategy: String
  ) -> Bool {
    let sanitized = sanitizeIdentifierComponent(id)
    guard !sanitized.isEmpty else {
      NSLog("[starling.bg] beginContinuedTask rejected empty id")
      return false
    }
    let fullIdentifier = identifierPrefix + sanitized
    let session = Session(
      id: id,
      fullIdentifier: fullIdentifier,
      title: title,
      subtitle: subtitle,
      totalUnits: totalUnits
    )

    lock.lock()
    if sessions[id] != nil {
      lock.unlock()
      NSLog("[starling.bg] beginContinuedTask duplicate active id=\(id)")
      return false
    }
    sessions[id] = session
    lock.unlock()

    let registered = BGTaskScheduler.shared.register(
      forTaskWithIdentifier: fullIdentifier,
      using: queue
    ) { [weak self] task in
      self?.handleLaunch(session: session, task: task)
    }

    guard registered else {
      lock.lock()
      sessions.removeValue(forKey: id)
      lock.unlock()
      NSLog("[starling.bg] failed to register BGContinuedProcessingTask \(fullIdentifier)")
      return false
    }

    let request = BGContinuedProcessingTaskRequest(
      identifier: fullIdentifier,
      title: title,
      subtitle: subtitle
    )
    request.strategy = (strategy == "queue") ? .queue : .fail

    do {
      try BGTaskScheduler.shared.submit(request)
      NSLog("[starling.bg] submitted BGContinuedProcessingTask \(fullIdentifier)")
      return true
    } catch {
      lock.lock()
      sessions.removeValue(forKey: id)
      lock.unlock()
      NSLog("[starling.bg] failed to submit BGContinuedProcessingTask \(fullIdentifier): \(error)")
      return false
    }
  }

  func updateProgress(
    id: String,
    completedUnits: Int64,
    totalUnits: Int64?,
    title: String?,
    subtitle: String?
  ) {
    var attachedTask: BGContinuedProcessingTask?
    var appliedTotal: Int64 = 1
    var appliedCompleted: Int64 = 0
    var appliedTitle: String = ""
    var appliedSubtitle: String = ""

    lock.lock()
    guard let session = sessions[id],
          !session.ended,
          !session.expired,
          !session.taskCompleted
    else {
      lock.unlock()
      return
    }
    if let totalUnits = totalUnits {
      session.totalUnits = max(1, totalUnits)
    }
    session.completedUnits = max(0, min(completedUnits, session.totalUnits))
    if let title = title {
      session.title = title
    }
    if let subtitle = subtitle {
      session.subtitle = subtitle
    }
    attachedTask = session.task
    appliedTotal = session.totalUnits
    appliedCompleted = session.completedUnits
    appliedTitle = session.title
    appliedSubtitle = session.subtitle
    lock.unlock()

    if let task = attachedTask {
      task.progress.totalUnitCount = appliedTotal
      task.progress.completedUnitCount = appliedCompleted
      task.updateTitle(appliedTitle, subtitle: appliedSubtitle)
    }
  }

  func endTask(id: String, success: Bool) {
    var taskToComplete: BGContinuedProcessingTask?
    var totalUnits: Int64 = 0
    var identifierToCancel: String?

    lock.lock()
    guard let session = sessions.removeValue(forKey: id) else {
      lock.unlock()
      return
    }
    session.ended = true
    session.endSuccess = success
    if let task = session.task, !session.taskCompleted {
      session.taskCompleted = true
      taskToComplete = task
      totalUnits = session.totalUnits
    } else if session.task == nil {
      identifierToCancel = session.fullIdentifier
    }
    lock.unlock()

    if let task = taskToComplete {
      if success && totalUnits > 0 {
        task.progress.completedUnitCount = totalUnits
      }
      task.setTaskCompleted(success: success)
      NSLog("[starling.bg] completed BGContinuedProcessingTask id=\(id) success=\(success)")
    } else if let identifier = identifierToCancel {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
      NSLog("[starling.bg] cancelled pre-launch BGContinuedProcessingTask \(identifier)")
    }
  }

  private func handleLaunch(session: Session, task: BGTask) {
    guard let continuedTask = task as? BGContinuedProcessingTask else {
      NSLog("[starling.bg] unexpected BGTask type for \(session.fullIdentifier)")
      task.setTaskCompleted(success: false)
      return
    }

    var alreadyEnded = false
    var recordedSuccess = true
    var initialTotal: Int64 = 1
    var initialCompleted: Int64 = 0
    var initialTitle = ""
    var initialSubtitle = ""

    lock.lock()
    if session.ended {
      alreadyEnded = true
      recordedSuccess = session.endSuccess
      session.taskCompleted = true
      sessions.removeValue(forKey: session.id)
    } else {
      initialTotal = session.totalUnits
      initialCompleted = session.completedUnits
      initialTitle = session.title
      initialSubtitle = session.subtitle
    }
    lock.unlock()

    if alreadyEnded {
      NSLog(
        "[starling.bg] BGContinuedProcessingTask launched after Dart finished " +
        "(\(session.fullIdentifier)); completing immediately success=\(recordedSuccess)"
      )
      continuedTask.setTaskCompleted(success: recordedSuccess)
      return
    }

    continuedTask.progress.totalUnitCount = initialTotal
    continuedTask.progress.completedUnitCount = initialCompleted
    continuedTask.updateTitle(initialTitle, subtitle: initialSubtitle)
    continuedTask.expirationHandler = { [weak self] in
      self?.handleExpiration(session: session, task: continuedTask)
    }

    var endedDuringSetup = false
    var latestTotal = initialTotal
    var latestCompleted = initialCompleted
    var latestTitle = initialTitle
    var latestSubtitle = initialSubtitle

    lock.lock()
    if session.ended {
      endedDuringSetup = true
      recordedSuccess = session.endSuccess
      session.taskCompleted = true
      sessions.removeValue(forKey: session.id)
    } else {
      session.task = continuedTask
      latestTotal = session.totalUnits
      latestCompleted = session.completedUnits
      latestTitle = session.title
      latestSubtitle = session.subtitle
    }
    lock.unlock()

    if endedDuringSetup {
      if recordedSuccess && latestTotal > 0 {
        continuedTask.progress.completedUnitCount = latestTotal
      }
      continuedTask.setTaskCompleted(success: recordedSuccess)
      return
    }

    if latestTotal != initialTotal ||
        latestCompleted != initialCompleted ||
        latestTitle != initialTitle ||
        latestSubtitle != initialSubtitle {
      continuedTask.progress.totalUnitCount = latestTotal
      continuedTask.progress.completedUnitCount = latestCompleted
      continuedTask.updateTitle(latestTitle, subtitle: latestSubtitle)
    }

    NSLog("[starling.bg] BGContinuedProcessingTask active \(session.fullIdentifier)")
  }

  private func handleExpiration(session: Session, task: BGContinuedProcessingTask) {
    var shouldNotify = false

    lock.lock()
    if !session.taskCompleted && !session.expired {
      session.expired = true
      sessions.removeValue(forKey: session.id)
      shouldNotify = true
    }
    lock.unlock()

    guard shouldNotify else { return }
    NSLog("[starling.bg] BGContinuedProcessingTask expired/cancelled \(session.fullIdentifier)")

    let finishOnce: () -> Void = { [weak self] in
      self?.completeTaskOnce(session: session, task: task, success: false)
    }

    // Safety net: ensure setTaskCompleted(success: false) still runs promptly
    // even if Dart does not reply within 2 seconds.
    queue.asyncAfter(deadline: .now() + 2.0) {
      finishOnce()
    }

    onExpired(session.id, finishOnce)
  }

  private func completeTaskOnce(
    session: Session,
    task: BGContinuedProcessingTask,
    success: Bool
  ) {
    var shouldComplete = false
    lock.lock()
    if !session.taskCompleted {
      session.taskCompleted = true
      sessions.removeValue(forKey: session.id)
      shouldComplete = true
    }
    lock.unlock()

    if shouldComplete {
      task.setTaskCompleted(success: success)
    }
  }

  private func sanitizeIdentifierComponent(_ raw: String) -> String {
    let allowed = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
    )
    return String(raw.unicodeScalars.filter { allowed.contains($0) })
  }
}
#endif
