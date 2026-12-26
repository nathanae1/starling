@preconcurrency import Flutter
import Foundation
import Network
#if compiler(>=6.2) && canImport(WiFiAware)
import WiFiAware
#endif

/// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ NAN) proximity discovery & local TCP
/// proxy plugin.
///
/// Mirrors `MdnsPlugin`'s narrow native boundary:
/// - `isSupported` -> Bool (true iff running iOS 26+ on Wi-Fi Aware hardware)
/// - `start` (`pubkey`, `port`) -> starts publishing & browsing
///   `_starling-aware._tcp`, forwards inbound Wi-Fi Aware TCP streams to the
///   local `shelf` HTTP server on `127.0.0.1:<port>`, and exposes each
///   discovered peer via a local loopback proxy (`127.0.0.1:<proxyPort>`) so
///   Dart's `PeerReachabilityMonitor` & `LanNetworkService` talk to nearby
///   peers with zero wire-protocol changes.
/// - `stop` -> tears down listener, browser, and local proxies, emits `cleared`.
/// - `rescan` -> restarts browse cycle.
///
/// Gracefully falls back to a clean no-op (`isSupported == false`) on older OS
/// versions, simulators, or hardware without Wi-Fi Aware.
public class WifiAwarePlugin: NSObject, FlutterPlugin {
  private static let methodChannelName = "org.starlingsocial.wifi_aware"
  private static let eventChannelName = "org.starlingsocial.wifi_aware/peers"
  private static let serviceName = "_starling-aware._tcp"

  private let streamHandler = WifiAwareStreamHandler()

  /// Type-erased iOS 26+ coordinator so `WifiAwarePlugin` stays compatible with
  /// older deployment targets and toolchains.
  private var coordinatorStorage: AnyObject?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = WifiAwarePlugin()

    let methodChannel = FlutterMethodChannel(
      name: methodChannelName, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: methodChannel)

    let eventChannel = FlutterEventChannel(
      name: eventChannelName, binaryMessenger: registrar.messenger())
    eventChannel.setStreamHandler(instance.streamHandler)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(checkSupported())

    case "start":
      guard let args = call.arguments as? [String: Any],
        let pubkey = args["pubkey"] as? String,
        let port = args["port"] as? Int
      else {
        result(
          FlutterError(
            code: "invalid-args", message: "start requires pubkey + port",
            details: nil))
        return
      }
      startAware(pubkey: pubkey, port: port, result: result)

    case "stop":
      stopAware()
      result(nil)

    case "rescan":
      rescanAware()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func checkSupported() -> Bool {
    #if compiler(>=6.2) && canImport(WiFiAware)
    if #available(iOS 26.0, *) {
      return WACapabilities.supportedFeatures.contains(.wifiAware)
    }
    #endif
    return false
  }

  private func startAware(pubkey: String, port: Int, result: @escaping FlutterResult) {
    #if compiler(>=6.2) && canImport(WiFiAware)
    if #available(iOS 26.0, *) {
      guard WACapabilities.supportedFeatures.contains(.wifiAware) else {
        result(nil)
        return
      }
      let coord = ensureCoordinator()
      coord.start(pubkey: pubkey, shelfPort: port)
      result(nil)
      return
    }
    #endif
    result(nil)
  }

  private func stopAware() {
    #if compiler(>=6.2) && canImport(WiFiAware)
    if #available(iOS 26.0, *), let coord = coordinatorStorage as? WifiAwareCoordinator {
      coord.stop(emitCleared: true)
    }
    #endif
  }

  private func rescanAware() {
    #if compiler(>=6.2) && canImport(WiFiAware)
    if #available(iOS 26.0, *), let coord = coordinatorStorage as? WifiAwareCoordinator {
      coord.rescan()
    }
    #endif
  }

  #if compiler(>=6.2) && canImport(WiFiAware)
  @available(iOS 26.0, *)
  private func ensureCoordinator() -> WifiAwareCoordinator {
    if let existing = coordinatorStorage as? WifiAwareCoordinator {
      return existing
    }
    let handler = streamHandler
    let created = WifiAwareCoordinator(
      serviceName: WifiAwarePlugin.serviceName,
      emit: { payload in
        handler.send(payload)
      }
    )
    coordinatorStorage = created
    return created
  }
  #endif
}

private final class WifiAwareStreamHandler: NSObject, FlutterStreamHandler, @unchecked Sendable {
  private let lock = NSLock()
  private var sink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    lock.withLock { sink = events }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    lock.withLock { sink = nil }
    return nil
  }

  func send(_ payload: [String: Any]) {
    let copied = NSDictionary(dictionary: payload)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let currentSink = self.lock.withLock { self.sink }
      currentSink?(copied)
    }
  }
}

#if compiler(>=6.2) && canImport(WiFiAware)
@available(iOS 26.0, *)
private final class WifiAwareCoordinator: @unchecked Sendable {
  private struct PeerProxy {
    let deviceId: WAPairedDevice.ID
    let pubkey: String
    let localPort: UInt16
    let listener: NWListener
  }

  private let serviceName: String
  private let emit: @Sendable ([String: Any]) -> Void
  private let queue = DispatchQueue(label: "org.starlingsocial.wifi_aware")
  private let lock = NSLock()

  private var localPubkey: String?
  private var localShelfPort: UInt16 = 0
  private var listenerTask: Task<Void, Never>?
  private var browserTask: Task<Void, Never>?
  private var peerProxies: [WAPairedDevice.ID: PeerProxy] = [:]
  private var probingDevices: Set<WAPairedDevice.ID> = []

  init(serviceName: String, emit: @escaping @Sendable ([String: Any]) -> Void) {
    self.serviceName = serviceName
    self.emit = emit
  }

  func start(pubkey: String, shelfPort: Int) {
    guard shelfPort > 0 && shelfPort <= Int(UInt16.max) else { return }
    stop(emitCleared: false)

    lock.lock()
    localPubkey = pubkey
    localShelfPort = UInt16(shelfPort)
    lock.unlock()

    startPublisherListener(shelfPort: UInt16(shelfPort))
    startSubscriberBrowser(localPubkey: pubkey)
  }

  func stop(emitCleared: Bool) {
    listenerTask?.cancel()
    listenerTask = nil
    browserTask?.cancel()
    browserTask = nil

    lock.lock()
    let proxies = Array(peerProxies.values)
    peerProxies.removeAll()
    probingDevices.removeAll()
    localPubkey = nil
    localShelfPort = 0
    lock.unlock()

    for proxy in proxies {
      proxy.listener.cancel()
    }
    if emitCleared {
      emit(["event": "cleared"])
    }
  }

  func rescan() {
    lock.lock()
    let pubkey = localPubkey
    let proxies = Array(peerProxies.values)
    peerProxies.removeAll()
    probingDevices.removeAll()
    lock.unlock()

    browserTask?.cancel()
    browserTask = nil
    for proxy in proxies {
      proxy.listener.cancel()
    }
    emit(["event": "cleared"])
    if let pubkey {
      startSubscriberBrowser(localPubkey: pubkey)
    }
  }

  // MARK: - Inbound: Wi-Fi Aware NetworkListener -> local shelf HTTP server

  private func startPublisherListener(shelfPort: UInt16) {
    guard let service = WAPublishableService.allServices[serviceName] else {
      NSLog("[starling.wifi_aware] publishable service \(serviceName) not declared in Info.plist")
      return
    }

    listenerTask = Task { [weak self] in
      do {
        let listener = try NetworkListener(
          for: .wifiAware(.connecting(to: service, from: .allPairedDevices))
        ) {
          TCP()
        }
        try await listener.run { [weak self] waConn in
          guard let self else { return }
          Task {
            await self.bridgeInboundToShelf(waConn: waConn, shelfPort: shelfPort)
          }
        }
      } catch is CancellationError {
        // Expected on stop().
      } catch {
        NSLog("[starling.wifi_aware] publisher listener ended: \(error)")
      }
    }
  }

  private func bridgeInboundToShelf(waConn: NetworkConnection<TCP>, shelfPort: UInt16) async {
    guard let port = NWEndpoint.Port(rawValue: shelfPort) else { return }
    let localConn = NetworkConnection(to: .hostPort(host: .ipv4(.loopback), port: port)) {
      TCP()
    }
    await Self.pipeBidirectional(a: waConn, b: localConn)
  }

  // MARK: - Outbound: Wi-Fi Aware NetworkBrowser -> local loopback proxy per peer

  private func startSubscriberBrowser(localPubkey: String) {
    guard let service = WASubscribableService.allServices[serviceName] else {
      NSLog("[starling.wifi_aware] subscribable service \(serviceName) not declared in Info.plist")
      return
    }

    browserTask = Task { [weak self] in
      do {
        let browser = NetworkBrowser(
          for: .wifiAware(.connecting(to: .allPairedDevices, from: service))
        )
        try await browser.run { [weak self] endpoints in
          guard let self else { return }
          self.reconcileEndpoints(endpoints, localPubkey: localPubkey)
        }
      } catch is CancellationError {
        // Expected on stop()/rescan().
      } catch {
        NSLog("[starling.wifi_aware] subscriber browser ended: \(error)")
      }
    }
  }

  private func reconcileEndpoints(_ endpoints: [WAEndpoint], localPubkey: String) {
    let activeIds = Set(endpoints.map { $0.device.id })

    // Tear down proxies for devices that disappeared.
    lock.lock()
    let goneIds = peerProxies.keys.filter { !activeIds.contains($0) }
    var removed: [PeerProxy] = []
    for id in goneIds {
      if let proxy = peerProxies.removeValue(forKey: id) {
        removed.append(proxy)
      }
      probingDevices.remove(id)
    }
    lock.unlock()

    for proxy in removed {
      proxy.listener.cancel()
      emit(["event": "peer-lost", "pubkey": proxy.pubkey])
    }

    // Probe newly discovered endpoints to learn their Starling pubkey via
    // `GET /status`, then expose a local loopback TCP proxy for Dart.
    for endpoint in endpoints {
      let id = endpoint.device.id
      lock.lock()
      let alreadyKnown = peerProxies[id] != nil || probingDevices.contains(id)
      if !alreadyKnown {
        probingDevices.insert(id)
      }
      lock.unlock()
      if alreadyKnown { continue }

      Task { [weak self] in
        guard let self else { return }
        await self.setupPeerProxy(endpoint: endpoint, localPubkey: localPubkey)
      }
    }
  }

  private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false
    func trySet() -> Bool {
      lock.withLock {
        if triggered { return false }
        triggered = true
        return true
      }
    }
  }

  private func setupPeerProxy(endpoint: WAEndpoint, localPubkey: String) async {
    let deviceId = endpoint.device.id
    defer {
      lock.withLock {
        _ = probingDevices.remove(deviceId)
      }
    }

    guard let remotePubkey = await fetchRemotePubkey(endpoint: endpoint),
      !remotePubkey.isEmpty,
      remotePubkey != localPubkey
    else {
      return
    }

    // Bind a local loopback TCP listener on an ephemeral port that forwards
    // every accepted connection from Dart's `http.Client` to `endpoint`.
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

    guard let localListener = try? NWListener(using: params) else { return }

    let readyPort: UInt16? = await withCheckedContinuation { continuation in
      let once = OnceFlag()
      localListener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          guard once.trySet() else { return }
          continuation.resume(returning: localListener.port?.rawValue)
        case .failed, .cancelled:
          guard once.trySet() else { return }
          continuation.resume(returning: nil)
        default:
          break
        }
      }
      localListener.newConnectionHandler = { localConn in
        localConn.start(queue: self.queue)
        Task {
          await self.bridgeOutboundFromLoopback(localConn: localConn, endpoint: endpoint)
        }
      }
      localListener.start(queue: queue)
    }

    guard let proxyPort = readyPort, proxyPort != 0 else {
      localListener.cancel()
      return
    }

    let (stopped, old): (Bool, PeerProxy?) = lock.withLock {
      if self.localPubkey == nil {
        return (true, nil)
      }
      let prev = peerProxies.updateValue(
        PeerProxy(
          deviceId: deviceId,
          pubkey: remotePubkey,
          localPort: proxyPort,
          listener: localListener
        ),
        forKey: deviceId
      )
      return (false, prev)
    }
    if stopped {
      localListener.cancel()
      return
    }

    old?.listener.cancel()
    emit([
      "event": "peer-found",
      "pubkey": remotePubkey,
      "host": "127.0.0.1",
      "port": Int(proxyPort),
    ])
  }

  /// Performs a minimal `GET /status` over the Wi-Fi Aware link to read the
  /// peer's Starling pubkey (same endpoint `PeerReachabilityMonitor` uses).
  private func fetchRemotePubkey(endpoint: WAEndpoint) async -> String? {
    let conn = NetworkConnection(to: endpoint) { TCP() }
    let req = Data("GET /status HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
    do {
      try await conn.send(req, endOfStream: true)
      var collected = Data()
      while collected.count < 64 * 1024 {
        let msg = try await conn.receive(atLeast: 1, atMost: 8192)
        if !msg.content.isEmpty {
          collected.append(msg.content)
        }
        if msg.metadata.endOfStream { break }
      }
      guard let separator = collected.range(of: Data("\r\n\r\n".utf8)) else { return nil }
      let body = collected[separator.upperBound...]
      if let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
        let pubkey = obj["pubkey"] as? String
      {
        return pubkey
      }
    } catch {
      NSLog("[starling.wifi_aware] status probe failed: \(error)")
    }
    return nil
  }

  private func bridgeOutboundFromLoopback(localConn: NWConnection, endpoint: WAEndpoint) async {
    let waConn = NetworkConnection(to: endpoint) { TCP() }
    await withTaskGroup(of: Void.self) { group in
      // Local NWConnection -> Wi-Fi Aware NetworkConnection<TCP>
      group.addTask {
        while true {
          let chunk: (Data?, Bool) = await withCheckedContinuation { cont in
            localConn.receive(minimumIncompleteLength: 1, maximumLength: 32768) {
              data, _, isComplete, error in
              if error != nil {
                cont.resume(returning: (nil, true))
              } else {
                cont.resume(returning: (data, isComplete))
              }
            }
          }
          if let data = chunk.0, !data.isEmpty {
            do {
              try await waConn.send(data, endOfStream: chunk.1)
            } catch {
              break
            }
          } else if chunk.1 {
            try? await waConn.send(Data(), endOfStream: true)
            break
          }
          if chunk.1 { break }
        }
      }
      // Wi-Fi Aware NetworkConnection<TCP> -> Local NWConnection
      group.addTask {
        while true {
          do {
            let msg = try await waConn.receive(atLeast: 1, atMost: 32768)
            let isEof = msg.metadata.endOfStream
            if !msg.content.isEmpty {
              let ok: Bool = await withCheckedContinuation { cont in
                localConn.send(
                  content: msg.content,
                  contentContext: isEof ? .finalMessage : .defaultMessage,
                  isComplete: isEof,
                  completion: .contentProcessed { err in
                    cont.resume(returning: err == nil)
                  }
                )
              }
              if !ok { break }
            }
            if isEof { break }
          } catch {
            break
          }
        }
        localConn.cancel()
      }
      await group.waitForAll()
    }
  }

  private static func pipeBidirectional(
    a: NetworkConnection<TCP>,
    b: NetworkConnection<TCP>
  ) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        while true {
          do {
            let msg = try await a.receive(atLeast: 1, atMost: 32768)
            let eof = msg.metadata.endOfStream
            if !msg.content.isEmpty || eof {
              try await b.send(msg.content, endOfStream: eof)
            }
            if eof { break }
          } catch {
            break
          }
        }
      }
      group.addTask {
        while true {
          do {
            let msg = try await b.receive(atLeast: 1, atMost: 32768)
            let eof = msg.metadata.endOfStream
            if !msg.content.isEmpty || eof {
              try await a.send(msg.content, endOfStream: eof)
            }
            if eof { break }
          } catch {
            break
          }
        }
      }
      await group.waitForAll()
    }
  }
}
#endif
