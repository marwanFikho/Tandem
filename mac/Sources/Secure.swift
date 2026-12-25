import CryptoKit
import Foundation

/// Pairing secret and per-connection encryption. Mirrors android/.../Link.java; change both together.
///
/// Handshake (each message is a 4-byte big-endian length followed by the body):
///   phone -> mac  "TND1" + phone ephemeral P-256 public key (65 bytes)
///   mac -> phone  mac ephemeral public key (65) + HMAC(psk, "S" + both keys)
///   phone -> mac  HMAC(psk, "C" + both keys)
/// Everything after that is AES-256-GCM with one key and one counter per direction.
enum Pairing {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") // 32 symbols, no I O 0 1

    static func newCode() -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<20).map { _ in alphabet[Int(rng.next(upperBound: UInt32(32)))] }) // 100 bits
    }
    static func pretty(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 5).map { String(code.dropFirst($0).prefix(5)) }.joined(separator: "-")
    }
    static func psk(_ code: String) -> SymmetricKey {
        SymmetricKey(data: Data(SHA256.hash(data: Data(("tandem-psk" + code).utf8))))
    }
}

struct SessionKeys { let rx: SymmetricKey; let tx: SymmetricKey }

struct ServerHandshake {
    let psk: SymmetricKey
    private let priv = P256.KeyAgreement.PrivateKey()
    private var keys = Data()
    private var peer: P256.KeyAgreement.PublicKey?

    init(psk: SymmetricKey) { self.psk = psk }

    mutating func reply(toHello d: Data) -> Data? {
        let d = Data(d)
        guard d.count == 69, d.prefix(4) == Data("TND1".utf8),
              let p = try? P256.KeyAgreement.PublicKey(x963Representation: d.dropFirst(4)) else { return nil }
        peer = p
        let mine = priv.publicKey.x963Representation
        keys = Data(d.dropFirst(4)) + mine
        return mine + Data(HMAC<SHA256>.authenticationCode(for: Data("S".utf8) + keys, using: psk))
    }

    func finish(_ mac: Data) -> SessionKeys? {
        guard let peer, HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("C".utf8) + keys, using: psk),
              let z = try? priv.sharedSecretFromKeyAgreement(with: peer) else { return nil }
        let ikm = z.withUnsafeBytes { Data($0) } + psk.withUnsafeBytes { Data($0) }
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(SHA256.hash(data: keys)),
                                         info: Data("tandem".utf8), outputByteCount: 64).withUnsafeBytes { Data($0) }
        return SessionKeys(rx: SymmetricKey(data: okm.prefix(32)), tx: SymmetricKey(data: okm.suffix(32)))
    }
}

struct Sealer {
    let key: SymmetricKey
    private var counter: UInt64 = 0
    init(key: SymmetricKey) { self.key = key }
    private mutating func nonce() -> AES.GCM.Nonce {
        var d = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { d.append(contentsOf: $0) }
        counter += 1
        return try! AES.GCM.Nonce(data: d)
    }
    mutating func seal(_ d: Data) -> Data {
        let b = try! AES.GCM.seal(d, using: key, nonce: nonce())
        return b.ciphertext + b.tag
    }
    mutating func open(_ d: Data) -> Data? {
        guard d.count >= 16 else { return nil }
        let n = nonce()
        guard let b = try? AES.GCM.SealedBox(nonce: n, ciphertext: d.dropLast(16), tag: d.suffix(16)) else { return nil }
        return try? AES.GCM.open(b, using: key)
    }
}

extension Data {
    var be32: Int { reduce(0) { $0 << 8 | Int($1) } }
    static func be32(_ v: Int) -> Data { Swift.withUnsafeBytes(of: UInt32(v).bigEndian) { Data($0) } }
}
