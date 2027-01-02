import Flutter
import UIKit

import CryptoKit
import Security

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
  struct Session: Decodable {
    let scope,endpoint,pin,authority,device,token,key,proof: String
    let until: Int64
    let cellular: Bool
    let maxCellularBytes: Int
  }
  static func hash(_ data: Data) -> String {
    SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
  }

  private final class Pin: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let digest: String
    init(_ value:String) { digest=value }
    func urlSession(_ session:URLSession,didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping(URLSession.AuthChallengeDisposition,URLCredential?)->Void) {
      guard challenge.protectionSpace.authenticationMethod==NSURLAuthenticationMethodServerTrust,
            let trust=challenge.protectionSpace.serverTrust,
            let leaf=(SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
            NoteBridge.hash(SecCertificateCopyData(leaf) as Data)==digest else {
        completionHandler(.cancelAuthenticationChallenge,nil)
        return
      }
      completionHandler(.useCredential,URLCredential(trust:trust))
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,
                    willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,
                    completionHandler:@escaping(URLRequest?)->Void) { completionHandler(nil) }
  }
  private static var pooled: (Data,URLSession)?
  @MainActor static func post(_ id:String,_ bytes:Data) async throws -> Data {
    guard let data=try read(id),let keyData=try read("key-"+id) else { throw Failure.unregistered }
    let cfg=try JSONDecoder().decode(Session.self,from:data)
    let key=try Curve25519.Signing.PrivateKey(rawRepresentation:keyData)
    let now=Int64(Date().timeIntervalSince1970*1000)
    let path="/host/tnote"
    guard cfg.until>now,let url=URL(string:cfg.endpoint+path),url.scheme=="https",
          url.path==path,url.user==nil,url.password==nil,url.query==nil,url.fragment==nil,
          cfg.key==key.publicKey.rawRepresentation.base64EncodedString() else { throw Failure.expired }
    if pooled?.0 != data {
      pooled?.1.invalidateAndCancel()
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
      pooled=(data,URLSession(configuration:config,delegate:Pin(cfg.pin),delegateQueue:nil))
    }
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
    let (body,response)=try await pooled!.1.data(for:request)
    let code=(response as? HTTPURLResponse)?.statusCode
    if code==403 || code==401 { throw Failure.denied }
    guard code==200,body.count<=5600000,try read(id)==data else { throw Failure.network }
    return body
  }
}
