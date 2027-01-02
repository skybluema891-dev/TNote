import Flutter
import UIKit

import CryptoKit
import Security
import Network

class SceneDelegate: FlutterSceneDelegate {
  private let appGroup = "group.com.tnote.app"
  private var dartReady = false
  private var pendingDocuments: [String] = []
  private var launchingWithURL = false
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    bindDocuments()
    let urls = connectionOptions.urlContexts.map(\.url)
    if !urls.isEmpty {
      launchingWithURL = true
      DispatchQueue.main.async { [weak self] in
        self?.open(urls)
        self?.launchingWithURL = false
      }
    }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    open(URLContexts.map(\.url))
  }

  private func open(_ urls: [URL]) {
    guard let controller = window?.rootViewController as? FlutterViewController else { return }
    let channel = FlutterMethodChannel(
      name: "com.tnote.app/documents",
      binaryMessenger: controller.binaryMessenger
    )
    if urls.contains(where: { $0.scheme == "tnote" }), dartReady {
      channel.invokeMethod("sharedTextAvailable", arguments: nil)
    }
    for url in urls where url.scheme == "tnote" && url.host == "drive" {
      if url.path.range(of:"^/[a-f0-9]{64}$",options:.regularExpression) != nil {
        pendingDocuments.append("tnote://drive"+url.path)
      }
    }
    let files = urls.filter(\.isFileURL)
    pendingDocuments.append(contentsOf: files.map(\.path))
    deliverPendingDocuments(channel)
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    bindDocuments()
  }

  private func bindDocuments() {
    guard let controller = window?.rootViewController as? FlutterViewController else { return }
    let channel = FlutterMethodChannel(
      name: "com.tnote.app/documents",
      binaryMessenger: controller.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "hasPendingDocuments": result(self.launchingWithURL || !self.pendingDocuments.isEmpty)
      case "driveRoot": result(NoteBridge.root?.path)
      case "driveOpen":
        UIApplication.shared.open(URL(string:"ma-drive-tnote://open")!,options:[:]) { result($0) }
      case "driveRequest":
        guard let action=call.arguments as? String,
              action.range(of:"^(resume|create)/[a-f0-9]{64}$",options:.regularExpression) != nil,
              let root=NoteBridge.root else { result(false); return }
        // Only a one-time selector leaves the shared container.
        let ticket=UUID().uuidString.lowercased()
        do {
          try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
          try Data(action.utf8).write(to:root.appendingPathComponent("request-"+ticket),
                                     options:[.atomic,.completeFileProtection])
        } catch { result(false); return }
        UIApplication.shared.open(URL(string:"ma-drive-tnote://request/"+ticket)!,options:[:]) { result($0) }
      case "driveExpiry":
        guard let args = call.arguments as? [String:Any], let id = args["id"] as? String,
              id.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let scope = args["scope"] as? String else { result(nil); return }
        do {
          guard let data = try NoteBridge.read(id),
                let cfg = try? JSONDecoder().decode(NoteBridge.Session.self, from: data),
                cfg.scope == scope, try NoteBridge.read("key-" + id) != nil else {
            result(nil); return
          }
          result(NSNumber(value: cfg.until))
        } catch { result(FlutterError(code:"locked",message:nil,details:nil)) }
      case "drivePost":
        guard let args=call.arguments as? [String:Any],let id=args["id"] as? String,
              id.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil,
              let body=args["body"] as? FlutterStandardTypedData else {
          result(FlutterError(code:"invalid",message:nil,details:nil)); return
        }
        Task { @MainActor in
          do { result(FlutterStandardTypedData(bytes:try await NoteBridge.post(id,body.data))) }
          catch NoteBridge.Failure.expired { result(FlutterError(code:"renew",message:nil,details:nil)) }
          catch NoteBridge.Failure.denied { result(FlutterError(code:"denied",message:nil,details:nil)) }
          catch NoteBridge.Failure.unregistered { result(FlutterError(code:"unregistered",message:nil,details:nil)) }
          catch NoteBridge.Failure.locked { result(FlutterError(code:"locked",message:nil,details:nil)) }
          catch { result(FlutterError(code:"offline",message:nil,details:nil)) }
        }
      case "documentsReady":
        self.dartReady = true
        self.deliverPendingDocuments(channel)
        result(nil)
      case "consumeSharedText":
        result(self.queuedSharedText())
      case "acknowledgeSharedText":
        guard let id = call.arguments as? String else {
          result(FlutterError(code: "INVALID_ID", message: "共有データの識別子がありません。", details: nil))
          return
        }
        self.removeSharedText(id: id)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func deliverPendingDocuments(_ channel: FlutterMethodChannel) {
    guard dartReady, !pendingDocuments.isEmpty else { return }
    let paths = pendingDocuments
    pendingDocuments.removeAll()
    channel.invokeMethod("openDocuments", arguments: paths)
  }

  private func queueDirectory() -> URL? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
      .appendingPathComponent("SharedTextQueue", isDirectory: true)
  }

  private func queuedSharedText() -> [[String: Any]] {
    guard let directory = queueDirectory(),
      let urls = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.creationDateKey],
        options: [.skipsHiddenFiles]
      )
    else { return [] }
    return urls
      .filter { $0.pathExtension == "json" }
      .compactMap { url in
        guard let data = try? Data(contentsOf: url),
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return value
      }
      .sorted {
        ($0["createdAt"] as? String ?? "") < ($1["createdAt"] as? String ?? "")
      }
  }

  private func removeSharedText(id: String) {
    guard let directory = queueDirectory() else { return }
    let safeID = id.replacingOccurrences(of: "/", with: "_")
    try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(safeID).json"))
  }

}


private enum NoteBridge {
  static let group = "group.com.tnote.app.drive"
  static var root: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
      .appendingPathComponent("NoteRooms", isDirectory: true)
  }
  static func query(_ id: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.tnote.app.drive.v1",
     kSecAttrAccessGroup as String: group,
     kSecAttrAccount as String: id]
  }
  static func read(_ id: String) throws -> Data? {
    var q = query(id)
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw Failure.locked }
    return data
  }
  enum Failure: Error { case locked, expired, network, denied, unregistered }
  struct Session: Decodable, Equatable {
    let hostId, hostKey: String?
    let scope,endpoint,pin,authority,device,token,key,proof: String
    let until: Int64
    let cellular: Bool
    let maxCellularBytes: Int
  }
  static func hash(_ data: Data) -> String {
    SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
  }

  // A Host restart replaces the TLS leaf. Authenticate the replacement
  // with MA Drive's existing public challenge, before releasing the POST.
  struct HostIdentity: Decodable {
    let id, certificate, signature: String
    func verifies(_ cfg: Session, challenge: String, digest: String) throws -> Bool {
      guard id == cfg.hostId, certificate == digest,
            let encoded = cfg.hostKey, let raw = Data(base64Encoded: encoded),
            let signed = Data(base64Encoded: signature) else { return false }
      let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
      let message = try JSONSerialization.data(withJSONObject:
        ["MA-Drive-TLS-v1", cfg.authority, id, challenge, digest], options: [.withoutEscapingSlashes])
      return key.isValidSignature(signed, for: message)
    }
  }

  // A document delegate is the only credential used on this connection.
  // The Host uses a private, rotating certificate on its Tailscale address.
  static func vpnHost(_ cfg: Session) -> String? {
    guard cfg.cellular, cfg.maxCellularBytes > 0, let url=URL(string:cfg.endpoint),
          url.scheme=="https", url.port==45841, url.path.isEmpty, url.query==nil,
          url.fragment==nil, url.user==nil, url.password==nil, let host=url.host else { return nil }
    let literal=host.trimmingCharacters(in:CharacterSet(charactersIn:"[]"))
    if let addr=IPv4Address(literal) {
      return addr.rawValue[0]==100 && (64...127).contains(addr.rawValue[1]) ? literal : nil
    }
    if let addr=IPv6Address(literal), !literal.contains("%"),
       addr.rawValue.starts(with:[0xfd,0x7a,0x11,0x5c,0xa1,0xe0]) { return literal }
    return nil
  }

  // HTTP/1.0 with Connection: close avoids ambiguous framing and redirects.
  // This path accepts only the Host's small, non-compressed responses.
  static func response(_ data:Data, limit:Int) throws -> (Data,Int) {
    guard let range=data.range(of:Data("\r\n\r\n".utf8)), range.lowerBound<=16384,
          let head=String(data:data[..<range.lowerBound],encoding:.utf8) else { throw Failure.network }
    let lines=head.components(separatedBy:"\r\n")
    let status=lines[0].split(separator:" ")
    guard status.count>=2, ["HTTP/1.0","HTTP/1.1"].contains(String(status[0])),
          let code=Int(status[1]) else { throw Failure.network }
    let body=Data(data[range.upperBound...])
    guard body.count<=limit else {throw Failure.network}
    var length=false
    for line in lines.dropFirst() {
      let parts=line.split(separator:":",maxSplits:1,omittingEmptySubsequences:false)
      guard parts.count==2 else {throw Failure.network}
      let name=parts[0].trimmingCharacters(in:.whitespaces).lowercased()
      if name=="content-encoding" || name=="transfer-encoding" {throw Failure.network}
      if name=="content-length" {
        guard !length, Int(parts[1].trimmingCharacters(in:.whitespaces))==body.count else {throw Failure.network}
        length=true
      }
    }
    return (body,code)
  }

  private final class Tunnel: @unchecked Sendable {
    private let queue=DispatchQueue(label:"com.tnote.drive.request")
    private let connection:NWConnection
    private var received=Data()
    private var completion:CheckedContinuation<Data,Error>?
    private let limit:Int
    init(host:String, pin:Pin, limit:Int, mobile:Bool) {
      self.limit=limit
      let options=NWProtocolTLS.Options()
      let tls=options.securityProtocolOptions
      sec_protocol_options_set_min_tls_protocol_version(tls,.TLSv12)
      sec_protocol_options_set_verify_block(tls,{ _, trust, complete in
        let peer=sec_trust_copy_ref(trust).takeRetainedValue()
        guard let leaf=(SecTrustCopyCertificateChain(peer) as? [SecCertificate])?.first else {
          complete(false);return
        }
        complete(pin.accepts(leaf))
      },queue)
      let params=NWParameters(tls:options,tcp:NWProtocolTCP.Options())
      params.prohibitConstrainedPaths=true
      params.prohibitExpensivePaths = !mobile
      if !mobile {params.prohibitedInterfaceTypes=[.cellular]}
      connection=NWConnection(host:NWEndpoint.Host(host),port:45841,using:params)
    }
    private func finish(_ result:Result<Data,Error>) {
      guard let done=completion else {return}
      completion=nil
      connection.stateUpdateHandler=nil
      connection.cancel()
      done.resume(with:result)
    }
    private func receive() {
      connection.receive(minimumIncompleteLength:1,maximumLength:65536) { [self] chunk,_,end,error in
        if let error {finish(.failure(error));return}
        if let chunk {received.append(chunk)}
        if received.count>limit+16388 {finish(.failure(Failure.network));return}
        if end { finish(.success(received)) }
        else if completion != nil { receive() }
      }
    }
    func send(_ data:Data) async throws -> Data {
      try await withCheckedThrowingContinuation { done in
        queue.async { [self] in
          completion=done
          connection.stateUpdateHandler={ [self] state in
            switch state {
            case .failed(let error), .waiting(let error): finish(.failure(error))
            case .ready:
              connection.stateUpdateHandler=nil
              connection.send(content:data, completion:.contentProcessed { [self] error in
                if let error {finish(.failure(error))} else {receive()}
              })
            default: break
            }
          }
          queue.asyncAfter(deadline:.now()+12) { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
          connection.start(queue:queue)
        }
      }
    }
  }

  private static func tunnel(_ cfg:Session, host:String, pin:Pin, path:String,
      headers:[String:String]=[:], body:Data?=nil, mobile:Bool) async throws -> (Data,Int) {
    let authority=host.contains(":") ? "[\(host)]" : host
    var head="\(body == nil ? "GET" : "POST") \(path) HTTP/1.0\r\nHost: \(authority):45841\r\nConnection: close\r\n"
    for (name,value) in headers {
      guard !value.contains("\r"), !value.contains("\n") else {throw Failure.network}
      head+="\(name): \(value)\r\n"
    }
    if let body {head+="Content-Length: \(body.count)\r\n"}
    var packet=Data((head+"\r\n").utf8)
    if let body {packet.append(body)}
    let limit=body == nil ? 4096 : 5600000
    let wire=Tunnel(host:host,pin:pin,limit:limit,mobile:mobile)
    return try response(try await wire.send(packet),limit:limit)
  }

  private static func confirm(_ cfg: Session, id: String, digest: String) async throws -> Bool {
    var random = [UInt8](repeating: 0, count: 24)
    guard cfg.hostKey != nil, cfg.hostId != nil,
          SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { return false }
    let nonce = Data(random).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    guard let url = URL(string: cfg.endpoint + "/tls-identity?challenge=" + nonce) else { return false }
    // The probe is pinned to exactly the candidate leaf, with no credentials,
    // body, redirects, shared cache or recursive certificate refresh.
    let body:Data
    if let host=vpnHost(cfg) {
      let (reply,status)=try await tunnel(cfg,host:host,pin:Pin(digest),
        path:"/tls-identity?challenge="+nonce,mobile:cfg.maxCellularBytes>4096)
      guard status==200 else {return false}
      body=reply
    } else {
      let probe = URLSession(configuration: configuration(cfg), delegate: Pin(digest), delegateQueue: nil)
      defer { probe.invalidateAndCancel() }
      let (reply, response) = try await probe.data(for: URLRequest(url: url))
      guard (response as? HTTPURLResponse)?.statusCode == 200,
            reply.count <= 4096 else { return false }
      body=reply
    }
    let identity = try JSONDecoder().decode(HostIdentity.self, from: body)
    guard try identity.verifies(cfg, challenge: nonce, digest: digest),
          let current = try read(id),
          try JSONDecoder().decode(Session.self, from: current) == cfg,
          cfg.until > Int64(Date().timeIntervalSince1970 * 1000) else { return false }
    return true
  }

  private final class Pin: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let digest: String
    private let lock = NSLock()
    private var replacement: String?
    var candidate: String? {
      lock.lock()
      defer { lock.unlock() }
      return replacement
    }
    init(_ value: String) { digest = value }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
      guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust,
            let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
        completionHandler(.cancelAuthenticationChallenge, nil)
        return
      }
      guard accepts(leaf) else { completionHandler(.cancelAuthenticationChallenge,nil);return }
      completionHandler(.useCredential, URLCredential(trust: trust))
    }
    func accepts(_ leaf:SecCertificate) -> Bool {
      let hash = NoteBridge.hash(SecCertificateCopyData(leaf) as Data)
      if hash != digest {
        if #available(iOS 18.0, *),
           let start = SecCertificateCopyNotValidBeforeDate(leaf) as Date?,
           let end = SecCertificateCopyNotValidAfterDate(leaf) as Date?,
           start <= Date(), end > Date() {
          lock.lock()
          replacement = hash
          lock.unlock()
        }
        return false
      }
      return true
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,
                    willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,
                    completionHandler:@escaping(URLRequest?)->Void) { completionHandler(nil) }
  }
  private static func configuration(_ cfg: Session) -> URLSessionConfiguration {
    let config=URLSessionConfiguration.ephemeral
    config.allowsCellularAccess=cfg.cellular
    config.allowsExpensiveNetworkAccess=cfg.cellular
    config.allowsConstrainedNetworkAccess=false
    config.waitsForConnectivity=false
    config.urlCache=nil
    config.httpShouldSetCookies=false
    config.urlCredentialStorage=nil
    config.timeoutIntervalForRequest=7
    config.timeoutIntervalForResource=25
    return config
  }
  // Keep only the latest transport outcome locally. Never log URLs, request
  // contents, enrollment data, document identifiers or server responses.
  @MainActor private static func outcome(_ stage: String, _ code: Int, _ cfg: Session) {
    let key = "TNoteLastDriveTransport"
    let label = "\(stage)/\(code)/\(cfg.cellular ? "mobile" : "local")"
    if UserDefaults.standard.string(forKey:key) != label {
      UserDefaults.standard.set(label,forKey:key)
    }
  }
  @MainActor private static var pooled: (data: Data, client: URLSession, pin: Pin)?
  @MainActor private static func connect(_ cfg: Session, _ data: Data, _ digest: String) {
    pooled?.client.invalidateAndCancel()
    let pin = Pin(digest)
    pooled = (data, URLSession(configuration: configuration(cfg), delegate: pin, delegateQueue: nil), pin)
  }
  @MainActor static func post(_ id:String,_ bytes:Data) async throws -> Data {
    guard let data=try read(id),let keyData=try read("key-"+id) else { throw Failure.unregistered }
    let cfg=try JSONDecoder().decode(Session.self,from:data)
    let key=try Curve25519.Signing.PrivateKey(rawRepresentation:keyData)
    let now=Int64(Date().timeIntervalSince1970*1000)
    let path="/host/tnote"
    guard cfg.until>now,let url=URL(string:cfg.endpoint+path),url.scheme=="https",
          url.path==path,url.user==nil,url.password==nil,url.query==nil,url.fragment==nil,
          cfg.key==key.publicKey.rawRepresentation.base64EncodedString() else { throw Failure.expired }
    if pooled?.data != data { connect(cfg, data, cfg.pin) }
    guard let active = pooled else { throw Failure.network }
    var nonceBytes=[UInt8](repeating:0,count:24)
    guard SecRandomCopyBytes(kSecRandomDefault,24,&nonceBytes)==errSecSuccess else { throw Failure.locked }
    let nonce=Data(nonceBytes).base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
    let digest=hash(bytes)
    let message=try JSONSerialization.data(withJSONObject:["MA-Drive-request-v1",cfg.authority,
        cfg.device,"POST",path,"",String(now),nonce,digest],options:[.withoutEscapingSlashes])
    var request=URLRequest(url:url)
    let bodyInfo=try JSONSerialization.jsonObject(with:bytes) as? [String:Any]
    let total=bodyInfo?["size"] as? Int ?? 0
    request.allowsCellularAccess=cfg.cellular && total < cfg.maxCellularBytes
    request.allowsExpensiveNetworkAccess=request.allowsCellularAccess
    request.httpMethod="POST"
    request.httpBody=bytes
    request.allHTTPHeaderFields=[
      "Content-Type":"application/octet-stream","x-ma-device":cfg.device,
      "x-ma-drive-token":cfg.token,"x-ma-nonce":nonce,"x-ma-time":String(now),
      "x-ma-signature":try key.signature(for:message).base64EncodedString(),
      "x-ma-body":digest,"x-ma-note":cfg.scope,"x-ma-note-key":cfg.key,
      "x-ma-note-proof":cfg.proof,"x-ma-note-until":String(cfg.until)]
    let body:Data
    let code:Int?
    do {
      if let host=vpnHost(cfg) {
        let reply=try await tunnel(cfg,host:host,pin:active.pin,path:path,
          headers:request.allHTTPHeaderFields ?? [:],body:bytes,mobile:request.allowsCellularAccess)
        body=reply.0
        code=reply.1
      } else {
        let (reply,response)=try await active.client.data(for: request)
        body=reply
        code=(response as? HTTPURLResponse)?.statusCode
      }
    } catch {
      outcome("transport", (error as NSError).code, cfg)
      // End the rejected handshake first. URLSession can serialize requests
      // to the same origin while its trust callback is outstanding.
      if let candidate = active.pin.candidate, pooled?.client === active.client,
         try await confirm(cfg, id: id, digest: candidate),
         pooled?.client === active.client {
        outcome("revalidated", 0, cfg)
        connect(cfg, data, candidate)
      }
      // DriveSync will retry from the journal with a new nonce and signature.
      throw Failure.network
    }
    outcome("response", code ?? 0, cfg)
    if code==403 || code==401 { throw Failure.denied }
    guard code==200,body.count<=5600000,try read(id)==data else { throw Failure.network }
    return body
  }
}
