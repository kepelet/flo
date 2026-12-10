//
//  APIServiceMockTests.swift
//  floTests
//

import XCTest

@testable import flo

/// Network tests backed by `MockURLProtocol` instead of a live Navidrome
/// server. These exercise the same endpoint surface as the old
/// NavidromeIntegrationTests without requiring credentials.
final class APIServiceMockTests: XCTestCase {

  private let baseURL = "https://mock.example"

  // MARK: - Fixtures

  private static let userAuthJSON =
    #"{"id":"u1","name":"Test User","username":"testuser","isAdmin":true,"subsonicSalt":"salt","subsonicToken":"token-123","token":"nd-token-123"}"#

  private static let albumsJSON =
    #"[{"id":"al1","name":"Test Album","albumArtist":"Test Artist","artist":"Test Artist","genre":"Rock","minYear":2020}]"#

  private static let artistsJSON =
    #"[{"id":"ar1","name":"Test Artist","orderArtistName":"Test Artist","stats":{"producer":null,"composer":null,"artist":null,"maincredit":null,"albumartist":null,"arranger":null,"engineer":null,"performer":null,"mixer":null,"lyricist":null,"conductor":null},"size":0,"albumCount":1,"songCount":10,"missing":false,"createdAt":"2024-01-01T00:00:00Z","updatedAt":"2024-01-01T00:00:00Z"}]"#

  private static let songsJSON =
    #"[{"id":"song1","title":"Test Song","artist":"Test Artist","albumId":"al1","album":"Test Album","trackNumber":1,"discNumber":1,"bitRate":320,"sampleRate":44100,"suffix":"mp3","duration":180.0,"mediaFileId":"song1","starred":true}]"#

  private static let playlistsJSON =
    #"[{"id":"pl1","name":"Test Playlist","comment":"A comment","public":false,"ownerName":"Test User","coverArtId":"pl1"}]"#

  private static let radiosJSON =
    #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"flo","serverVersion":"0.54.0","openSubsonic":true,"internetRadioStations":{"internetRadioStation":[{"id":"r1","name":"Radio 1","streamUrl":"https://example.com/stream"}]}}}"#

  private static let scanStatusJSON =
    #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"flo","serverVersion":"0.54.0","openSubsonic":true,"scanStatus":{"scanning":false,"count":100,"folderCount":10,"lastScan":"2024-01-01T00:00:00Z"}}}"#

  // MARK: - Setup

  override func setUp() {
    super.setUp()

    UserDefaultsManager.serverBaseURL = baseURL

    // Simulate a logged-in session so Subsonic URLs (star/unstar/scan) are well-formed.
    let auth = UserAuth(
      id: "u1", username: "testuser", name: "Test User", isAdmin: true,
      subsonicSalt: "salt", subsonicToken: "token-123", token: "nd-token-123")
    AuthService.shared.setCreds(auth)

    MockURLProtocol.reset()
    registerStubs()

    APIManager.extraProtocolClasses = [MockURLProtocol.self]
    APIManager.shared.reconfigureSession()
  }

  override func tearDown() {
    MockURLProtocol.reset()
    APIManager.extraProtocolClasses = []
    APIManager.shared.reconfigureSession()

    UserDefaultsManager.removeObject(key: UserDefaultsKeys.serverURL)
    try? KeychainManager.removeAuthCreds()
    try? KeychainManager.removeAuthPassword()

    super.tearDown()
  }

  private func registerStubs() {
    MockURLProtocol.stub("POST", "/auth/login") { request in
      let body = Self.requestBody(request)

      if body.contains("invalid_user") {
        return .init(statusCode: 401, json: #"{"error":"invalid username or password"}"#)
      }

      return .init(json: Self.userAuthJSON)
    }

    MockURLProtocol.stubJSON("GET", "/api/album", json: Self.albumsJSON)
    MockURLProtocol.stubJSON("GET", "/api/artist", json: Self.artistsJSON)
    MockURLProtocol.stubJSON("GET", "/api/song", json: Self.songsJSON)
    MockURLProtocol.stubJSON("GET", "/api/playlist", json: Self.playlistsJSON)
    MockURLProtocol.stubJSON("GET", "/rest/getInternetRadioStations", json: Self.radiosJSON)
    MockURLProtocol.stubJSON("GET", "/rest/getScanStatus", json: Self.scanStatusJSON)
    MockURLProtocol.stubJSON("GET", "/rest/star", json: "{}")
    MockURLProtocol.stubJSON("GET", "/rest/unstar", json: "{}")
  }

  private static func requestBody(_ request: URLRequest) -> String {
    if let body = request.httpBody {
      return String(data: body, encoding: .utf8) ?? ""
    }

    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }

      var data = Data()
      let bufferSize = 4096
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
      defer { buffer.deallocate() }

      while stream.hasBytesAvailable {
        let count = stream.read(buffer, maxLength: bufferSize)
        if count <= 0 { break }
        data.append(buffer, count: count)
      }

      return String(data: data, encoding: .utf8) ?? ""
    }

    return ""
  }

  // MARK: - Auth

  func testLogin_success() {
    let exp = expectation(description: "login")
    var loginResult: AuthResult<UserAuth>?

    AuthService.shared.login(serverUrl: baseURL, username: "testuser", password: "secret") {
      result in
      loginResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard let result = loginResult else {
      return XCTFail("No login result")
    }

    switch result {
    case .success(let auth):
      XCTAssertFalse(auth.id.isEmpty)
      XCTAssertFalse(auth.username.isEmpty)
      XCTAssertFalse(auth.subsonicToken.isEmpty)

      AuthService.shared.setCreds(auth)
      XCTAssertFalse(AuthService.shared.getCreds(key: "NDToken").isEmpty)
      XCTAssertTrue(AuthService.shared.getCreds(key: "subsonicToken").contains(auth.username))

    case .failure(let error):
      XCTFail("Login failed: \(error)")
    }
  }

  func testLogin_invalidCredentials() {
    let exp = expectation(description: "login")
    var loginResult: AuthResult<UserAuth>?

    AuthService.shared.login(
      serverUrl: baseURL, username: "invalid_user", password: "wrong"
    ) { result in
      loginResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard let result = loginResult else {
      return XCTFail("No login result")
    }

    switch result {
    case .success:
      XCTFail("Expected login to fail with bad credentials")
    case .failure:
      break
    }
  }

  // MARK: - Albums

  func testGetAlbums() {
    let exp = expectation(description: "get albums")
    var albumsResult: Result<[Album], Error>?

    AlbumService.shared.getAlbum { result in
      albumsResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let albums) = albumsResult else {
      return XCTFail("getAlbum failed")
    }

    XCTAssertFalse(albums.isEmpty)
    XCTAssertFalse(albums[0].id.isEmpty)
    XCTAssertFalse(albums[0].name.isEmpty)
  }

  // MARK: - Artists

  func testGetArtists() {
    let exp = expectation(description: "get artists")
    var artistsResult: Result<[Artist], Error>?

    AlbumService.shared.getArtists { result in
      artistsResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let artists) = artistsResult else {
      return XCTFail("getArtists failed")
    }

    XCTAssertFalse(artists.isEmpty)
    XCTAssertFalse(artists[0].id.isEmpty)
    XCTAssertFalse(artists[0].name.isEmpty)
  }

  // MARK: - Songs

  func testGetAllSongs() {
    let exp = expectation(description: "get all songs")
    var songsResult: Result<[Song], Error>?

    AlbumService.shared.getAllSongs { result in
      songsResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let songs) = songsResult else {
      return XCTFail("getAllSongs failed")
    }

    XCTAssertFalse(songs.isEmpty)
    XCTAssertFalse(songs[0].id.isEmpty)
    XCTAssertFalse(songs[0].title.isEmpty)
  }

  // MARK: - Playlists

  func testGetPlaylists() {
    let exp = expectation(description: "get playlists")
    var playlistsResult: Result<[Playlist], Error>?

    AlbumService.shared.getPlaylists { result in
      playlistsResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let playlists) = playlistsResult else {
      return XCTFail("getPlaylists failed")
    }

    XCTAssertFalse(playlists.isEmpty)
    XCTAssertFalse(playlists[0].id.isEmpty)
    XCTAssertFalse(playlists[0].name.isEmpty)
  }

  // MARK: - Albums by artist

  func testGetAlbumsByArtist() {
    let exp = expectation(description: "get albums by artist")
    var albumsResult: Result<[Album], Error>?

    AlbumService.shared.getAlbumsByArtist(id: "ar1") { result in
      albumsResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success = albumsResult else {
      return XCTFail("getAlbumsByArtist failed")
    }
  }

  // MARK: - Radios

  func testGetRadios() {
    let exp = expectation(description: "get radios")
    var radiosResult: Result<[Radio], Error>?

    RadioService.shared.getAllRadios { result in
      radiosResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let radios) = radiosResult else {
      return XCTFail("getAllRadios failed")
    }

    XCTAssertFalse(radios.isEmpty)
    XCTAssertFalse(radios[0].id.isEmpty)
    XCTAssertFalse(radios[0].name.isEmpty)
    XCTAssertFalse(radios[0].streamUrl.isEmpty)
  }

  // MARK: - Stream URL

  func testBuildRemoteStreamUrl_containsCorrectParams() {
    let url = AlbumService.shared.buildRemoteStreamUrl(id: "test-song-id")

    XCTAssertTrue(url.contains(baseURL))
    XCTAssertTrue(url.contains("test-song-id"))
    XCTAssertTrue(url.contains("maxBitRate="))
    XCTAssertTrue(url.contains("format="))
  }

  // MARK: - Cover art URL

  func testGetAlbumCover_returnsValidURL() {
    let coverURL = AlbumService.shared.getAlbumCover(
      artistName: "Test Artist", albumName: "Test Album", albumId: "test-album-id")

    XCTAssertFalse(coverURL.isEmpty)
  }

  // MARK: - Scan status

  func testScanStatus() {
    let exp = expectation(description: "get scan status")
    var statusResult: Result<ScanStatusResponse, Error>?

    ScanStatusService.shared.getScanStatus { result in
      statusResult = result
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)

    guard case .success(let response) = statusResult else {
      return XCTFail("getScanStatus failed")
    }

    XCTAssertEqual(response.subsonicResponse.status, "ok")
  }

  // MARK: - Star / Unstar

  func testStarUnstarLifecycle() {
    let songsExp = expectation(description: "get songs")
    var songsResult: Result<[Song], Error>?

    AlbumService.shared.getAllSongs { result in
      songsResult = result
      songsExp.fulfill()
    }

    wait(for: [songsExp], timeout: 5)

    guard case .success(let songs) = songsResult, let testSong = songs.first else {
      return XCTFail("No songs available")
    }

    let starExp = expectation(description: "star")
    var starSuccess = false
    AlbumService.shared.starSong(id: testSong.id) { success in
      starSuccess = success
      starExp.fulfill()
    }
    wait(for: [starExp], timeout: 5)
    XCTAssertTrue(starSuccess)

    let checkExp = expectation(description: "check starred")
    var isNowStarred = false
    AlbumService.shared.isStarred(songId: testSong.id) { starred in
      isNowStarred = starred
      checkExp.fulfill()
    }
    wait(for: [checkExp], timeout: 5)
    XCTAssertTrue(isNowStarred)

    let unstarExp = expectation(description: "unstar")
    var unstarSuccess = false
    AlbumService.shared.unstarSong(id: testSong.id) { success in
      unstarSuccess = success
      unstarExp.fulfill()
    }
    wait(for: [unstarExp], timeout: 5)
    XCTAssertTrue(unstarSuccess)
  }

  // MARK: - Ghost-session recovery

  private func observeSessionExpired() -> (token: NSObjectProtocol, exp: XCTestExpectation) {
    let exp = expectation(description: "session expired notification")
    let token = NotificationCenter.default.addObserver(
      forName: .sessionExpired, object: nil, queue: .main
    ) { _ in
      exp.fulfill()
    }
    return (token, exp)
  }

  /// Subsonic servers answer bad credentials with HTTP 200 + status "failed"
  /// (error 40) instead of 401, so HTTP status alone can't detect it. Any
  /// Subsonic call returning that shape must trigger ghost-session recovery.
  func testSubsonicFailedStatus_authError_postsSessionExpired() {
    MockURLProtocol.stubJSON(
      "GET", "/rest/getScanStatus",
      json:
        #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome","serverVersion":"0.52.0","openSubsonic":true,"error":{"code":40,"message":"Wrong username or password"}}}"#
    )

    let (token, exp) = observeSessionExpired()
    defer { NotificationCenter.default.removeObserver(token) }

    ScanStatusService.shared.getScanStatus { _ in }

    wait(for: [exp], timeout: 5)
  }

  /// Non-auth Subsonic failures (missing param, version mismatch, folder not
  /// found, …) must NOT be treated as a session problem.
  func testSubsonicFailedStatus_nonAuthError_doesNotPost() {
    MockURLProtocol.stubJSON(
      "GET", "/rest/getScanStatus",
      json:
        #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome","serverVersion":"0.52.0","openSubsonic":true,"error":{"code":10,"message":"Required parameter missing"}}}"#
    )

    let unexpected = expectation(description: "unexpected session expiry")
    unexpected.isInverted = true
    let token = NotificationCenter.default.addObserver(
      forName: .sessionExpired, object: nil, queue: .main
    ) { _ in
      unexpected.fulfill()
    }
    defer { NotificationCenter.default.removeObserver(token) }

    let done = expectation(description: "scan status returned")
    ScanStatusService.shared.getScanStatus { _ in done.fulfill() }

    wait(for: [done], timeout: 5)
    wait(for: [unexpected], timeout: 0.5)
  }

  /// Regression guard: a plain 401 on an ND endpoint must still post
  /// .sessionExpired.
  func testNDEndpoint_401_postsSessionExpired() {
    MockURLProtocol.stubJSON("GET", "/api/album", statusCode: 401, json: "{}")

    let (token, exp) = observeSessionExpired()
    defer { NotificationCenter.default.removeObserver(token) }

    AlbumService.shared.getAlbum { _ in }

    wait(for: [exp], timeout: 5)
  }

  // MARK: - Token refresh (sliding ND session)

  func testNDEndpoint_adoptsRefreshedTokenHeader() {
    MockURLProtocol.stubJSON(
      "GET", "/api/album", json: Self.albumsJSON,
      headers: [API.NDAuthHeader: "refreshed-token"])

    let exp = expectation(description: "albums")
    AlbumService.shared.getAlbum { _ in exp.fulfill() }
    wait(for: [exp], timeout: 5)

    XCTAssertEqual(AuthService.shared.getCreds(key: "NDToken"), "refreshed-token")
  }

  func testNDEndpoint_401_doesNotAdoptTokenHeader() {
    MockURLProtocol.stubJSON(
      "GET", "/api/album", statusCode: 401, json: "{}",
      headers: [API.NDAuthHeader: "should-not-be-adopted"])

    let (token, expired) = observeSessionExpired()
    defer { NotificationCenter.default.removeObserver(token) }

    AlbumService.shared.getAlbum { _ in }
    wait(for: [expired], timeout: 5)

    XCTAssertEqual(AuthService.shared.getCreds(key: "NDToken"), "nd-token-123")
  }

  func testAdoptRefreshedToken_ignoresReplacedSession() {
    let stale = AuthService.shared.sessionSnapshot()

    AuthService.shared.setCreds(
      UserAuth(
        id: "u2", username: "other", name: "Other", isAdmin: false,
        subsonicSalt: "s", subsonicToken: "t", token: "other-token"))

    AuthService.shared.adoptRefreshedToken("late-token", for: stale)

    XCTAssertEqual(AuthService.shared.getCreds(key: "NDToken"), "other-token")
  }

  func testAdoptRefreshedToken_keepsSessionCurrent() {
    let snapshot = AuthService.shared.sessionSnapshot()

    AuthService.shared.adoptRefreshedToken("newer-token", for: snapshot)

    XCTAssertEqual(AuthService.shared.getCreds(key: "NDToken"), "newer-token")
    XCTAssertTrue(AuthService.shared.isCurrentSession(snapshot))
  }

  // MARK: - Silent re-authentication

  private func reauthenticate(username: String = "testuser") -> ReauthResult? {
    let exp = expectation(description: "reauth")
    var result: ReauthResult?

    AuthService.shared.reauthenticate(serverUrl: baseURL, username: username, password: "secret") {
      result = $0
      exp.fulfill()
    }

    wait(for: [exp], timeout: 5)
    return result
  }

  func testReauthenticate_success() {
    guard case .success(let auth)? = reauthenticate() else {
      return XCTFail("Expected success")
    }
    XCTAssertEqual(auth.username, "testuser")
  }

  func testReauthenticate_401_isRejected() {
    guard case .rejected? = reauthenticate(username: "invalid_user") else {
      return XCTFail("Expected rejected")
    }
  }

  func testReauthenticate_serverError_isUnreachable() {
    MockURLProtocol.stubJSON("POST", "/auth/login", statusCode: 403, json: "{}")

    guard case .unreachable? = reauthenticate() else {
      return XCTFail("A proxy 403 must not be treated as bad credentials")
    }
  }

  func testReauthenticate_transportFailure_isUnreachable() {
    MockURLProtocol.reset()

    guard case .unreachable? = reauthenticate() else {
      return XCTFail("Expected unreachable")
    }
  }

  // MARK: - Session expiry with "Save login info"

  /// The Keychain is unavailable to test hosts without entitlements (e.g. CI
  /// runners); skip the Keychain-backed tests there instead of failing.
  private func seedKeychain(token: String, password: String?) throws {
    let auth = UserAuth(
      id: "u1", username: "testuser", name: "Test User", isAdmin: true,
      subsonicSalt: "salt", subsonicToken: "token-123", token: token)
    let json = try String(data: JSONEncoder().encode(auth), encoding: .utf8)!

    do {
      try KeychainManager.setAuthCreds(newValue: json)
      if let password = password {
        try KeychainManager.setAuthPassword(newValue: password)
      }
    } catch {
      throw XCTSkip("Keychain unavailable in this test host: \(error)")
    }
  }

  private func seedSavedLogin() throws {
    try seedKeychain(token: "stale-token", password: "secret")
    UserDefaultsManager.saveLoginInfo = true
  }

  private func waitForMainQueue(_ seconds: TimeInterval = 0.5) {
    let exp = expectation(description: "main queue settled")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exp.fulfill() }
    wait(for: [exp], timeout: seconds + 2)
  }

  func testSessionExpired_withSavedLogin_reauthenticatesInsteadOfLoggingOut() throws {
    try seedSavedLogin()
    defer { UserDefaultsManager.saveLoginInfo = false }

    let viewModel = AuthViewModel()
    XCTAssertTrue(viewModel.isLoggedIn)
    waitForMainQueue()

    NotificationCenter.default.post(
      name: .sessionExpired, object: AuthService.shared.sessionSnapshot())
    waitForMainQueue()

    XCTAssertTrue(viewModel.isLoggedIn)
    XCTAssertEqual(try KeychainManager.getAuthPassword(), "secret")
    XCTAssertTrue(UserDefaultsManager.saveLoginInfo)
    XCTAssertEqual(AuthService.shared.getCreds(key: "NDToken"), "nd-token-123")
  }

  func testSessionExpired_withSavedLogin_serverUnreachable_keepsSession() throws {
    try seedSavedLogin()
    defer { UserDefaultsManager.saveLoginInfo = false }

    MockURLProtocol.stub("POST", "/auth/login") { _ in nil }

    let viewModel = AuthViewModel()
    waitForMainQueue()

    NotificationCenter.default.post(
      name: .sessionExpired, object: AuthService.shared.sessionSnapshot())
    waitForMainQueue()

    XCTAssertTrue(viewModel.isLoggedIn)
    XCTAssertEqual(try KeychainManager.getAuthPassword(), "secret")
  }

  func testSessionExpired_withSavedLogin_rejectedCredentials_logsOut() throws {
    try seedSavedLogin()
    defer { UserDefaultsManager.saveLoginInfo = false }

    MockURLProtocol.stubJSON(
      "POST", "/auth/login", statusCode: 401, json: #"{"error":"invalid username or password"}"#)

    let viewModel = AuthViewModel()
    waitForMainQueue()

    XCTAssertFalse(viewModel.isLoggedIn)
    XCTAssertNil(try KeychainManager.getAuthPassword())
    XCTAssertFalse(UserDefaultsManager.saveLoginInfo)
  }

  func testSessionExpired_withoutSavedLogin_logsOut() throws {
    try seedKeychain(token: "nd-token-123", password: nil)

    let viewModel = AuthViewModel()
    XCTAssertTrue(viewModel.isLoggedIn)
    waitForMainQueue()
    XCTAssertTrue(viewModel.isLoggedIn)

    NotificationCenter.default.post(
      name: .sessionExpired, object: AuthService.shared.sessionSnapshot())
    waitForMainQueue()

    XCTAssertFalse(viewModel.isLoggedIn)
    XCTAssertEqual(viewModel.username, "testuser")
    XCTAssertEqual(viewModel.serverUrl, baseURL)
  }

  // MARK: - Refresh failure flag (cache-stall UX)

  @MainActor
  func testRefreshFailure_marksRefreshFailed_andClearsOnSuccess() async {
    let vm = AlbumViewModel()

    // 400 fails the 200..<300 validation immediately (RetryPolicy would
    // otherwise delay a 5xx response with backoff).
    MockURLProtocol.stubJSON("GET", "/api/album", statusCode: 400, json: "{}")
    await vm.refreshAlbums()
    XCTAssertTrue(vm.refreshFailed)
    XCTAssertTrue(vm.albums.isEmpty)

    MockURLProtocol.stubJSON("GET", "/api/album", json: Self.albumsJSON)
    await vm.refreshAlbums()
    XCTAssertFalse(vm.refreshFailed)
    XCTAssertEqual(vm.albums.count, 1)
  }
}
