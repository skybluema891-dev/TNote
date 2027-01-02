
// Appended to the production NoteBridge by the native validation script.
private func verifyIdentity() throws {
  let signing = Curve25519.Signing.PrivateKey()
  let data: [String: Any] = [
    "hostId": "win1", "hostKey": signing.publicKey.rawRepresentation.base64EncodedString(),
    "authority": "test/a+b=", "endpoint": "https://127.0.0.1", "device": "mobile",
    "scope": "test", "pin": "old", "token": "", "key": "", "proof": "",
    "until": 1, "cellular": false, "maxCellularBytes": 0
  ]
  func config(_ input: [String: Any]) throws -> NoteBridge.Session {
    try JSONDecoder().decode(NoteBridge.Session.self, from: JSONSerialization.data(withJSONObject: input))
  }
  let cfg = try config(data)
  let message = Data(#"["MA-Drive-TLS-v1","test/a+b=","win1","nonce","leaf"]"#.utf8)
  let signature = try signing.signature(for: message).base64EncodedString()
  let identity = NoteBridge.HostIdentity(id: "win1", certificate: "leaf", signature: signature)
  func verify(_ grant: NoteBridge.Session, _ nonce: String = "nonce", _ leaf: String = "leaf") throws -> Bool {
    try identity.verifies(grant, challenge: nonce, digest: leaf)
  }
  let checks = try [
    verify(cfg), !verify(cfg, "stale"), !verify(cfg, "nonce", "other"),
    !verify(config(data.filter { !["hostId","hostKey"].contains($0.key) })),
    !verify(config(data.merging(["hostId":"win2"]) { _,new in new })),
    !verify(config(data.merging(["authority":"another"]) { _,new in new })),
    !verify(config(data.merging(["hostKey":Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()]) { _,new in new }))
  ]
  precondition(checks.allSatisfy { $0 })
  func vpn(_ address:String, _ allowed:Bool=true, _ size:Int=50000000) throws -> String? {
    try NoteBridge.vpnHost(config(data.merging(["endpoint":address,"cellular":allowed,"maxCellularBytes":size]){_,v in v}))
  }
  let sample="https://100.96.0.1:45841"
  let routes=try [
    vpn(sample)=="100.96.0.1",vpn(sample,false)==nil,vpn(sample,true,0)==nil,
    vpn("https://[fd7a:115c:a1e0::1]:45841") != nil,
    vpn("https://host.example:45841")==nil,vpn("https://100.64.0.1:80")==nil,
    vpn("https://203.0.113.1:45841")==nil,vpn("https://user@100.70.0.1:45841")==nil,
    vpn(sample+"/wrong")==nil,vpn("http://100.66.0.1:45841")==nil
  ]
  precondition(routes.allSatisfy { $0 })
  func response(_ reply:String) -> Bool {
    (try? NoteBridge.response(Data(reply.utf8),limit:2))?.1==200
  }
  let prefix="HTTP/1.0 200 OK\r\n"
  let framing=[
    response(prefix+"\r\n{}"),response(prefix+"Content-Length: 2\r\n\r\n{}"),
    !response(prefix+"Content-Length: 4\r\n\r\n{}"),!response(prefix+"\r\n123"),
    !response(prefix+"Transfer-Encoding: chunked\r\n\r\n{}"),
    !response(prefix+"Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}"),
    !response("HTTP/1.1 301 Moved\r\n\r\n")
  ]
  precondition(framing.allSatisfy { $0 })
  print("Host checks passed", checks.count, "VPN", routes.count, "Framing", framing.count)
}
try verifyIdentity()
