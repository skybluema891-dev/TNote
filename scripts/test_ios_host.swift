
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
  print("Host checks passed", checks.count)
}
try verifyIdentity()
