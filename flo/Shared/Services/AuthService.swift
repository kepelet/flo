//
//  AuthService.swift
//  flo
//
//  Created by rizaldy on 08/06/24.
//

import Alamofire
import Foundation
import Pulse

enum ReauthResult {
  case success(UserAuth)
  case rejected
  case unreachable
}

enum IAPSessionCheckResult {
  case valid
  case invalid(String)
  case unreachable
}

struct AuthSessionSnapshot: Equatable {
  let generation: UInt64
  let ndToken: String
  let subsonicCredentials: String
}

class AuthService {
  static let shared = AuthService()

  private var NDToken: String?
  private var subsonicParams: String?
  private var credentialGeneration: UInt64 = 0
  private let credentialsLock = NSLock()
  private var authMode: AuthMode = .standard
  private var lastTokenPersist = Date.distantPast
  private static let tokenPersistInterval: TimeInterval = 300

  private init() {
    if let jsonString = try? KeychainManager.getAuthCreds(),
      let jsonData = jsonString.data(using: .utf8)
    {
      if let data: UserAuth = try? JSONDecoder().decode(UserAuth.self, from: jsonData) {
        NDToken = data.token
        subsonicParams =
          "?u=\(data.username)&t=\(data.subsonicToken)&s=\(data.subsonicSalt)&v=\(AppMeta.subsonicApiVersion)&c=\(AppMeta.name)&f=json"
        credentialGeneration = 1
      }
    }

    if let mode = try? KeychainManager.getAuthMode() {
      authMode = mode
    }
  }

  func getCreds(key: String = "") -> String {
    let snapshot = sessionSnapshot()
    if key == "NDToken" {
      return snapshot.ndToken
    }

    if key == "subsonicToken" {
      return snapshot.subsonicCredentials
    }

    return ""
  }

  func sessionSnapshot() -> AuthSessionSnapshot {
    credentialsLock.lock()
    defer { credentialsLock.unlock() }
    return AuthSessionSnapshot(
      generation: credentialGeneration,
      ndToken: NDToken ?? "",
      subsonicCredentials: subsonicParams ?? ""
    )
  }

  func isCurrentSession(_ snapshot: AuthSessionSnapshot) -> Bool {
    credentialsLock.lock()
    defer { credentialsLock.unlock() }
    return credentialGeneration == snapshot.generation
  }

  func getAuthMode() -> AuthMode {
    return authMode
  }

  func setCreds(_ data: UserAuth) {
    let subsonicParams =
      "?u=\(data.username)&t=\(data.subsonicToken)&s=\(data.subsonicSalt)&v=\(AppMeta.subsonicApiVersion)&c=\(AppMeta.name)&f=json"

    credentialsLock.lock()
    defer { credentialsLock.unlock() }
    credentialGeneration &+= 1
    self.NDToken = data.token
    self.subsonicParams = subsonicParams
  }

  /// Adopts the sliding-window token Navidrome returns in `X-ND-Authorization`
  /// on every authenticated native API response. Without this the token
  /// issued at login hard-expires after `ND_SESSIONTIMEOUT` (48h by default)
  /// no matter how often the app is used.
  ///
  /// Ignored when the session the request was made under has since been
  /// replaced or cleared. The in-memory token is always updated; the Keychain
  /// copy is rewritten at most every `tokenPersistInterval` seconds.
  func adoptRefreshedToken(_ token: String, for snapshot: AuthSessionSnapshot) {
    guard !token.isEmpty else { return }

    credentialsLock.lock()
    guard credentialGeneration == snapshot.generation, NDToken != nil, NDToken != token else {
      credentialsLock.unlock()
      return
    }
    NDToken = token
    let shouldPersist = Date().timeIntervalSince(lastTokenPersist) >= Self.tokenPersistInterval
    if shouldPersist {
      lastTokenPersist = Date()
    }
    credentialsLock.unlock()

    if shouldPersist {
      persistToken(token)
    }
  }

  private func persistToken(_ token: String) {
    guard let jsonString = try? KeychainManager.getAuthCreds(),
      let jsonData = jsonString.data(using: .utf8),
      let stored = try? JSONDecoder().decode(UserAuth.self, from: jsonData)
    else { return }

    let updated = UserAuth(
      id: stored.id, username: stored.username, name: stored.name, isAdmin: stored.isAdmin,
      lastFMApiKey: stored.lastFMApiKey, subsonicSalt: stored.subsonicSalt,
      subsonicToken: stored.subsonicToken, token: token)

    guard let encoded = try? JSONEncoder().encode(updated),
      let encodedString = String(data: encoded, encoding: .utf8)
    else { return }

    try? KeychainManager.setAuthCreds(newValue: encodedString)
  }

  func clearCreds() {
    credentialsLock.lock()
    defer { credentialsLock.unlock() }
    credentialGeneration &+= 1
    NDToken = nil
    subsonicParams = nil
  }

  func setAuthMode(_ mode: AuthMode) {
    self.authMode = mode
    try? KeychainManager.setAuthMode(mode)
  }

  func login(
    serverUrl: String, username: String, password: String,
    completion: @escaping (AuthResult<UserAuth>) -> Void
  ) {
    let baseUrl = serverUrl.isEmpty ? UserDefaultsManager.serverBaseURL : serverUrl

    let url = "\(baseUrl)\(API.NDEndpoint.login)"

    let parameters: [String: Any] = ["username": username, "password": password]

    APIManager.shared.login(endpoint: url, parameters: parameters) {
      (response: DataResponse<UserAuth, AFError>) in
      switch response.result {
      case .success(let authResponse):
        // Set auth mode to standard for username/password login
        self.setAuthMode(.standard)
        completion(.success(authResponse))
      case .failure(let afError):
        ErrorHandler.handleFailure(afError, response: response) { result in
          // FIXME: temporary solution
          let debugResponse = response.debugDescription.replacingOccurrences(
            of: #"(?s)"password"\s*:\s*"([^"\\]*(?:\\.[^"\\]*)*)""#,
            with: #""password":"[REDACTED]""#,
            options: .regularExpression
          )

          // FIXME: move to general Logger
          LoggerStore.shared.storeMessage(
            label: "AuthService.login",
            level: .debug,
            message: debugResponse
          )
          completion(AuthResult(result: result))
        }
      }
    }
  }

  /// Re-authenticates with stored credentials without surfacing UI errors.
  /// Only an explicit 401 from the login endpoint (Navidrome's answer to bad
  /// credentials) counts as `.rejected`; timeouts, DNS/VPN failures, proxy 403s
  /// and 5xx responses are `.unreachable` so the
  /// caller can keep the existing session instead of discarding it.
  func reauthenticate(
    serverUrl: String, username: String, password: String,
    completion: @escaping (ReauthResult) -> Void
  ) {
    guard !serverUrl.isEmpty else {
      completion(.unreachable)
      return
    }

    let parameters: [String: Any] = ["username": username, "password": password]

    APIManager.shared.login(
      endpoint: "\(serverUrl)\(API.NDEndpoint.login)", parameters: parameters
    ) { (response: DataResponse<UserAuth, AFError>) in
      switch response.result {
      case .success(let authResponse):
        completion(.success(authResponse))
      case .failure(let error):
        let status = response.response?.statusCode ?? error.responseCode
        if status == 401 {
          completion(.rejected)
        } else {
          completion(.unreachable)
        }
      }
    }
  }

  /// Lightweight ND JWT liveness check for standard auth.
  /// Standard mode previously never revalidated (ghost session when ND token
  /// expires but Subsonic token still returns 200 for getScanStatus). Hits
  /// `GET /api/album?_start=0&_end=1` with Bearer token and maps 401/403 →
  /// .invalid so the caller can clear isLoggedIn.
  func verifyNDSession(
    serverUrl: String, token: String,
    completion: @escaping (IAPSessionCheckResult) -> Void
  ) {
    guard !serverUrl.isEmpty, !token.isEmpty,
      let url = URL(string: "\(serverUrl)/api/album?_start=0&_end=1")
    else {
      completion(.unreachable)
      return
    }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: API.NDAuthHeader)
    request.timeoutInterval = 10
    let session = sessionSnapshot()
    URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
      guard let http = response as? HTTPURLResponse else {
        completion(.unreachable)
        return
      }
      if http.statusCode == 401 || http.statusCode == 403 {
        completion(.invalid("Session expired"))
      } else if (200..<300).contains(http.statusCode) {
        if let refreshed = http.value(forHTTPHeaderField: API.NDAuthHeader) {
          self?.adoptRefreshedToken(refreshed, for: session)
        }
        completion(.valid)
      } else {
        completion(.unreachable)
      }
    }.resume()
  }

  func verifySubsonicAccess(
    _ userAuth: UserAuth,
    serverUrl: String,
    completion: @escaping (IAPSessionCheckResult) -> Void
  ) {
    guard var components = URLComponents(string: "\(serverUrl)/rest/ping") else {
      completion(.unreachable)
      return
    }

    components.queryItems = [
      URLQueryItem(name: "u", value: userAuth.username),
      URLQueryItem(name: "t", value: userAuth.subsonicToken),
      URLQueryItem(name: "s", value: userAuth.subsonicSalt),
      URLQueryItem(name: "v", value: AppMeta.subsonicApiVersion),
      URLQueryItem(name: "c", value: AppMeta.name),
      URLQueryItem(name: "f", value: "json"),
    ]

    guard let url = components.url else {
      completion(.unreachable)
      return
    }

    URLSession.shared.dataTask(with: URLRequest(url: url)) { data, response, _ in
      guard let httpResponse = response as? HTTPURLResponse else {
        completion(.unreachable)
        return
      }

      if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
        completion(.invalid("Authentication rejected by the server."))
        return
      }

      guard let data = data,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let subsonicResponse = json["subsonic-response"] as? [String: Any],
        let status = subsonicResponse["status"] as? String
      else {
        completion(.unreachable)
        return
      }

      if status == "ok" {
        completion(.valid)
      } else {
        let subsonicError = subsonicResponse["error"] as? [String: Any]
        let message =
          subsonicError?["message"] as? String ?? "Something went wrong with IAP Authentication."
        completion(.invalid(message))
      }
    }.resume()
  }
}
