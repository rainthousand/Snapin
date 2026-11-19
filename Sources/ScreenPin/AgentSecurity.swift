import Darwin
import Foundation
import Security

enum AgentPeerValidationError: Error, Equatable, LocalizedError {
  case invalidSocketDescriptor
  case credentialLookupFailed(code: Int32)
  case userMismatch(expected: uid_t, actual: uid_t)

  var errorDescription: String? {
    switch self {
    case .invalidSocketDescriptor:
      "Agent connection has an invalid socket descriptor."
    case let .credentialLookupFailed(code):
      "Agent peer credentials could not be verified (error \(code))."
    case .userMismatch:
      "Agent connection belongs to a different local user."
    }
  }
}

/// Abstracts Unix peer credentials so the same-user boundary can be tested without a live socket.
protocol AgentPeerCredentialProviding {
  func currentUserID() -> uid_t
  func peerUserID(forSocketDescriptor descriptor: Int32) throws -> uid_t
}

struct SystemAgentPeerCredentialProvider: AgentPeerCredentialProviding {
  func currentUserID() -> uid_t { geteuid() }

  func peerUserID(forSocketDescriptor descriptor: Int32) throws -> uid_t {
    guard descriptor >= 0 else { throw AgentPeerValidationError.invalidSocketDescriptor }
    var userID: uid_t = 0
    var groupID: gid_t = 0
    guard getpeereid(descriptor, &userID, &groupID) == 0 else {
      throw AgentPeerValidationError.credentialLookupFailed(code: errno)
    }
    return userID
  }
}

struct AgentPeerValidator {
  private let credentials: any AgentPeerCredentialProviding

  init(credentials: any AgentPeerCredentialProviding = SystemAgentPeerCredentialProvider()) {
    self.credentials = credentials
  }

  func validate(socketDescriptor: Int32) throws {
    guard socketDescriptor >= 0 else { throw AgentPeerValidationError.invalidSocketDescriptor }
    let current = credentials.currentUserID()
    let peer = try credentials.peerUserID(forSocketDescriptor: socketDescriptor)
    guard peer == current else {
      throw AgentPeerValidationError.userMismatch(expected: current, actual: peer)
    }
  }
}

enum AgentPairingTokenError: Error, Equatable, LocalizedError {
  case insufficientEntropy

  var errorDescription: String? {
    "Agent pairing tokens require at least 32 random bytes."
  }
}

enum AgentPairingToken {
  static let randomByteCount = 32

  static func generate(byteCount: Int = randomByteCount) throws -> String {
    var generator = SystemRandomNumberGenerator()
    return try generate(byteCount: byteCount, using: &generator)
  }

  static func generate<R: RandomNumberGenerator>(
    byteCount: Int = randomByteCount, using generator: inout R
  ) throws -> String {
    guard byteCount >= randomByteCount else { throw AgentPairingTokenError.insufficientEntropy }
    let bytes = (0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    return Data(bytes).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func isValid(_ token: String) -> Bool {
    token.utf8.count == 43
      && token.utf8.allSatisfy {
        ($0 >= Character("A").asciiValue! && $0 <= Character("Z").asciiValue!)
          || ($0 >= Character("a").asciiValue! && $0 <= Character("z").asciiValue!)
          || ($0 >= Character("0").asciiValue! && $0 <= Character("9").asciiValue!)
          || $0 == Character("-").asciiValue! || $0 == Character("_").asciiValue!
      }
  }

  /// Compares token bytes without returning early on the first different byte.
  static func securelyMatches(_ candidate: String, _ expected: String) -> Bool {
    let lhs = Array(candidate.utf8)
    let rhs = Array(expected.utf8)
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0
    for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
    return difference == 0
  }
}

enum AgentCodeSignatureValidationError: Error, Equatable {
  case peerPIDUnavailable
  case signingInformationUnavailable
  case unexpectedIdentifier
  case unexpectedExecutable
  case certificateMismatch
  case invalidDynamicCode

  /// Intentionally contains no executable path, certificate, or user data.
  var diagnosticReason: String {
    switch self {
    case .peerPIDUnavailable: "peer_pid_unavailable"
    case .signingInformationUnavailable: "signing_information_unavailable"
    case .unexpectedIdentifier: "unexpected_identifier"
    case .unexpectedExecutable: "helper_installation_changed"
    case .certificateMismatch: "certificate_mismatch"
    case .invalidDynamicCode: "invalid_running_signature"
    }
  }
}

struct AgentSignedProcessIdentity: Equatable {
  let identifier: String
  let executable: URL
  let leafCertificate: Data?
}

/// Kept separate from Security.framework lookups so upgrade and trust boundaries are testable.
/// A matching name or signer is not sufficient: rollback copies and arbitrary signed binaries
/// must never inherit the current installed helper's access to screen pixels.
struct AgentHelperTrustPolicy {
  let helperURL: URL
  let helperIdentifier: String

  func validate(peer: AgentSignedProcessIdentity, application: AgentSignedProcessIdentity) throws {
    guard peer.identifier == helperIdentifier else {
      throw AgentCodeSignatureValidationError.unexpectedIdentifier
    }
    guard peer.executable.standardizedFileURL == helperURL.standardizedFileURL else {
      throw AgentCodeSignatureValidationError.unexpectedExecutable
    }
    guard let peerCertificate = peer.leafCertificate, !peerCertificate.isEmpty,
      let applicationCertificate = application.leafCertificate,
      peerCertificate == applicationCertificate
    else { throw AgentCodeSignatureValidationError.certificateMismatch }
  }
}

/// Restricts the privileged socket to the helper nested in this exact signed app. UID validation
/// remains defense in depth; the kernel-supplied peer PID is never taken from request JSON.
struct AgentCodeSignatureValidator {
  let helperURL: URL
  let helperIdentifier: String

  init(bundleURL: URL = Bundle.main.bundleURL,
    helperIdentifier: String = "local.screenpin.mcp")
  {
    self.helperURL = bundleURL.appendingPathComponent("Contents/Helpers/snapin-mcp").standardizedFileURL
    self.helperIdentifier = helperIdentifier
  }

  func validate(socketDescriptor: Int32) throws {
    var peerPID: pid_t = 0
    var length = socklen_t(MemoryLayout.size(ofValue: peerPID))
    guard getsockopt(socketDescriptor, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &length) == 0,
      peerPID > 0
    else { throw AgentCodeSignatureValidationError.peerPIDUnavailable }
    let peer = try signingInformation(processID: peerPID)
    let current = try signingInformation(processID: getpid())
    try AgentHelperTrustPolicy(helperURL: helperURL, helperIdentifier: helperIdentifier)
      .validate(peer: peer, application: current)
  }

  private func signingInformation(processID: pid_t) throws
    -> AgentSignedProcessIdentity
  {
    let attributes = [kSecGuestAttributePid: NSNumber(value: processID)] as CFDictionary
    var dynamicCode: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &dynamicCode) == errSecSuccess,
      let dynamicCode
    else { throw AgentCodeSignatureValidationError.signingInformationUnavailable }
    // Signing metadata alone survives modification; validate the running guest before trusting it.
    guard SecCodeCheckValidity(dynamicCode, [], nil) == errSecSuccess else {
      throw AgentCodeSignatureValidationError.invalidDynamicCode
    }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(dynamicCode, [], &staticCode) == errSecSuccess,
      let staticCode
    else { throw AgentCodeSignatureValidationError.signingInformationUnavailable }
    var rawInformation: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode,
      SecCSFlags(rawValue: kSecCSSigningInformation), &rawInformation) == errSecSuccess,
      let information = rawInformation as? [String: Any],
      let identifier = information[kSecCodeInfoIdentifier as String] as? String,
      let executable = information[kSecCodeInfoMainExecutable as String] as? URL
    else { throw AgentCodeSignatureValidationError.signingInformationUnavailable }
    let certificate = (information[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
      .map { SecCertificateCopyData($0) as Data }
    return AgentSignedProcessIdentity(identifier: identifier, executable: executable,
      leafCertificate: certificate)
  }
}
