//
//  AuthViewModel.swift
//  flo
//
//  Created by rizaldy on 06/06/24.
//

import Foundation
import KeychainAccess
import UIKit

class AuthViewModel: ObservableObject {
  @Published var user: UserAuth?

  @Published var serverUrl: String = "" {
    didSet {
      validateURL()
    }
  }

  @Published var username: String = ""
  @Published var password: String = ""

  @Published var showAlert: Bool = false
  @Published var alertMessage: String = ""
  @Published var extraMessage: String = ""
  @Published var experimentalSaveLoginInfo: Bool = false

  @Published var isSubmitting: Bool = false
  @Published var isLoggedIn: Bool = false

  @Published var authMode: AuthMode = .standard

  static let shared = AuthViewModel()

  private func validateURL() {
    if serverUrl.lowercased().hasPrefix("http://") {
      extraMessage =
        "http:// is only supported within private IP ranges: 192.168.0.0/16, 10.0.0.0/8, and 172.16.0.0/12 — learn more at https://dub.sh/flo-ats"
    } else {
      extraMessage = ""
    }
  }

  init() {
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleSessionExpired(_:)), name: .sessionExpired, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleServerCameOnline), name: .networkBecameOnline, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleAppDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification, object: nil)

    // Remember the configured server even when logged out so the login form
    // is prefilled and HomeView can tell "logged out of a configured server"
    // apart from a fresh install.
    serverUrl = UserDefaultsManager.serverBaseURL

    do {
      if let jsonString = try KeychainManager.getAuthCreds(),
        let jsonData = jsonString.data(using: .utf8)
      {
        let data: UserAuth = try JSONDecoder().decode(UserAuth.self, from: jsonData)

        username = data.username

        authMode = AuthService.shared.getAuthMode()

        if authMode == .iap {
          user = UserAuth(
            id: data.id, username: data.username, name: data.name, isAdmin: data.isAdmin,
            lastFMApiKey: data.lastFMApiKey
          )
          AuthService.shared.setCreds(data)
          isLoggedIn = true
          verifyExistingSession()
        } else if UserDefaultsManager.saveLoginInfo, hasSavedPassword {
          user = UserAuth(
            id: data.id, username: data.username, name: data.name, isAdmin: data.isAdmin,
            lastFMApiKey: data.lastFMApiKey
          )
          AuthService.shared.setCreds(data)
          isLoggedIn = true

          // Restore the session optimistically and refresh the token in the
          // background. Blocking the UI on a login round-trip meant that a
          // launch while the server/VPN was unreachable dropped the user on
          // the login screen even though the credentials were still saved.
          reauthenticateWithSavedPassword()
        } else {
          user = UserAuth(
            id: data.id, username: data.username, name: data.name, isAdmin: data.isAdmin,
            lastFMApiKey: data.lastFMApiKey
          )
          AuthService.shared.setCreds(data)
          isLoggedIn = true

          // Standard auth was previously only revalidated at launch (IAP via
          // verifySubsonicAccess in 7a9f844). A stale ND JWT therefore
          // produced a ghost isLoggedIn=true while every /api/* returned
          // 401. Verify ND token in background; on 401/403 clear the
          // session so UI flips to .expired / login sheet instead of
          // hanging empty — and re-verify whenever the network comes back
          // or the app foregrounds, so a launch while the server was down
          // no longer leaves a ghost session.
          verifyExistingSession()
        }
      }
    } catch {
      print("Error loading data from Keychain: \(error)")
    }
  }

  private var isSessionVerificationInFlight = false
  private var isReauthenticationInFlight = false

  private var hasSavedPassword: Bool {
    guard let saved = try? KeychainManager.getAuthPassword() else { return false }
    return !saved.isEmpty
  }

  /// The server rejected the current session. With "Save login info" enabled
  /// the stored password can mint a fresh token, so only fall back to a full
  /// logout (which also wipes the saved password) when there is nothing to
  /// re-authenticate with or the server rejects the stored credentials.
  private func handleSessionRejected() {
    if authMode == .standard, UserDefaultsManager.saveLoginInfo, hasSavedPassword {
      reauthenticateWithSavedPassword()
    } else {
      logout()
    }
  }

  private func reauthenticateWithSavedPassword() {
    guard !isReauthenticationInFlight,
      let savedPassword = try? KeychainManager.getAuthPassword(), !savedPassword.isEmpty
    else { return }

    let name = user?.username ?? username
    let baseURL = UserDefaultsManager.serverBaseURL
    guard !name.isEmpty, !baseURL.isEmpty else { return }

    isReauthenticationInFlight = true
    let session = AuthService.shared.sessionSnapshot()

    AuthService.shared.reauthenticate(
      serverUrl: baseURL, username: name, password: savedPassword
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isReauthenticationInFlight = false
        guard AuthService.shared.isCurrentSession(session) else { return }

        switch result {
        case .success(let data):
          self.persistAuthData(data)
          self.isLoggedIn = true
          NetworkMonitor.shared.probeServerReachability()
        case .rejected:
          self.logout()
        case .unreachable:
          break
        }
      }
    }
  }

  /// Revalidates the restored session against the server.
  ///
  /// Runs on launch and again whenever the device network comes back online
  /// or the app becomes active. A one-shot check at launch is not enough:
  /// if the server was unreachable at launch the result was `.unreachable`
  /// (no logout) and the token could expire in the meantime, leaving a ghost
  /// login until a lucky 401.
  private func verifyExistingSession() {
    guard isLoggedIn, !isSessionVerificationInFlight, let user = user else { return }

    isSessionVerificationInFlight = true
    let verificationSession = AuthService.shared.sessionSnapshot()
    let baseURL = UserDefaultsManager.serverBaseURL

    let completion: (IAPSessionCheckResult) -> Void = { [weak self] result in
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isSessionVerificationInFlight = false
        guard AuthService.shared.isCurrentSession(verificationSession) else { return }

        if case .invalid = result {
          self.handleSessionRejected()
        }
      }
    }

    if authMode == .iap {
      AuthService.shared.verifySubsonicAccess(user, serverUrl: baseURL, completion: completion)
    } else {
      AuthService.shared.verifyNDSession(
        serverUrl: baseURL, token: verificationSession.ndToken, completion: completion)
    }
  }

  @objc private func handleServerCameOnline() {
    verifyExistingSession()
  }

  @objc private func handleAppDidBecomeActive() {
    verifyExistingSession()
  }

  @objc private func handleSessionExpired(_ notification: Notification) {
    guard let requestSession = notification.object as? AuthSessionSnapshot,
      AuthService.shared.isCurrentSession(requestSession)
    else { return }
    handleSessionRejected()
  }

  func login() {
    isSubmitting = true

    AuthService.shared.login(serverUrl: serverUrl, username: username, password: password) {
      result in
      switch result {
      case .success(let data):
        // persistAuthData mutates @Published state ("user"), so make sure the
        // whole success path runs on the main actor regardless of which queue
        // Alamofire delivered the response on.
        DispatchQueue.main.async {
          self.persistAuthData(data)

          if self.experimentalSaveLoginInfo {
            do {
              try KeychainManager.setAuthPassword(newValue: self.password)
              UserDefaultsManager.saveLoginInfo = true

              self.experimentalSaveLoginInfo = false
            } catch {
              print("error saving password to Keychain: \(error)")
            }
          }

          self.isSubmitting = false
          self.isLoggedIn = true
          self.username = ""
          self.password = ""
          self.serverUrl = ""
          NetworkMonitor.shared.probeServerReachability()
        }

      case .failure(let error):
        DispatchQueue.main.async {
          self.isSubmitting = false

          switch error {
          case .server(let message):
            self.alertMessage = message

          case .sessionExpired:
            self.alertMessage = "Session expired. Please log in again."

          case .unknown:
            self.alertMessage = "Unknown error ocurred"
          }

          self.showAlert = true
        }
      }
    }
  }

  // TODO: how to deal with "last playing" data?
  func logout() {
    let lastUsername = user?.username ?? ""

    do {
      try KeychainManager.removeAuthCreds()
      AuthService.shared.clearCreds()

      destroySavedPassword()

      if authMode == .iap {
        try? KeychainManager.removeAuthMode()
      }

      // Keep serverURL: re-login should be one tap away, and the Home dot
      // needs it to distinguish "logged out" from "fresh install".

      user = nil
      isLoggedIn = false
      authMode = .standard

      // Prefill the login form so re-login is one tap away.
      serverUrl = UserDefaultsManager.serverBaseURL
      if !lastUsername.isEmpty {
        username = lastUsername
      }
    } catch {
      print("error>>>>> \(error)")
    }
  }

  func destroySavedPassword() {
    do {
      try KeychainManager.removeAuthPassword()

      UserDefaultsManager.saveLoginInfo = false
      UserDefaultsManager.removeObject(key: UserDefaultsKeys.saveLoginInfo)
    } catch {
      print("error>>>>> \(error)")
    }
  }

  func persistAuthData(_ data: UserAuth) {
    do {
      let jsonData = try JSONEncoder().encode(data)
      let jsonString = String(data: jsonData, encoding: .utf8)!

      do {
        try KeychainManager.setAuthCreds(newValue: jsonString)
      } catch {
        print("Error saving auth creds to Keychain: \(error)")
      }

      AuthService.shared.setCreds(data)
      if !serverUrl.isEmpty {
        UserDefaultsManager.serverBaseURL = serverUrl
      }

      user = UserAuth(
        id: data.id, username: data.username, name: data.name, isAdmin: data.isAdmin,
        lastFMApiKey: data.lastFMApiKey
      )
    } catch {
      print("Error encoding auth data: \(error)")
    }
  }

}
