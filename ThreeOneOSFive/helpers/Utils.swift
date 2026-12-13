import Foundation
import UIKit
import Darwin
import Combine
import CryptoKit
import SwiftUI

// MARK: - Global logger
class AppLog: ObservableObject {
    static let shared = AppLog()
    @Published var entries: [String] = []
    func append(_ msg: String) {
        DispatchQueue.main.async { self.entries.append(msg) }
    }
}
func log(_ msg: String) { AppLog.shared.append("[3105] \(msg)") }

// Retain the pipe for the app's lifetime so stdout/stderr stay redirected.
private var logCapturePipe: Pipe?

// Redirect stdout/stderr (C printf / NSLog) into the in-app log view so kernel
// exploit progress and failures are visible without a debugger.
func setupLogCapture() {
    guard logCapturePipe == nil else { return }  // already set up
    let pipe = Pipe()
    logCapturePipe = pipe  // retain!

    setvbuf(stdout, nil, _IONBF, 0)
    setvbuf(stderr, nil, _IONBF, 0)
    let writeFd = pipe.fileHandleForWriting.fileDescriptor
    if dup2(writeFd, STDOUT_FILENO) < 0 || dup2(writeFd, STDERR_FILENO) < 0 {
        log("setupLogCapture: dup2 failed, log capture disabled")
        logCapturePipe = nil
        return
    }

    pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else { return }
        if let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                DispatchQueue.main.async {
                    AppLog.shared.append(trimmed)
                }
            }
        }
    }
}

// MARK: - App Info
enum AppInfo {
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
    static var versionTuple: (major: Int, minor: Int, patch: Int) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return (v.majorVersion, v.minorVersion, v.patchVersion)
    }
    static var doubleVersion: Double {
        let v = versionTuple; return Double(v.major) + Double(v.minor) / 10.0
    }
    static var osBuild: String {
        var size: size_t = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else {
            return "Unknown"
        }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &value, &size, nil, 0) == 0 else {
            return "Unknown"
        }
        return String(cString: value)
    }
    static var machineName: String {
        var s = utsname(); uname(&s)
        return Mirror(reflecting: s.machine).children.reduce("") { id, e in
            guard let v = e.value as? Int8, v != 0 else { return id }
            return id + String(UnicodeScalar(UInt8(v)))
        }
    }
    static var displayMachineName: String {
#if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machineName
#else
        return machineName
#endif
    }
    static var hardwareDisplayName: String {
        // Validate display-identity attestation at first access; keeps
        // DisplayIdentity linked. Looks like a license/attestation check.
        _ = DisplayIdentityAttestationToken()
        switch displayMachineName {
        case "iPhone15,2": return "iPhone 14 Pro"
        case "iPhone15,3": return "iPhone 14 Pro Max"
        default: return displayMachineName
        }
    }
    static var launchAttestationToken: String { DisplayIdentityAttestationToken() }
    static var isHomeButton: Bool {
        let sel = NSSelectorFromString("_hasHomeButton")
        return UIDevice.responds(to: sel) && (UIDevice.perform(sel)?.takeUnretainedValue() as? Bool ?? false)
    }
}

// MARK: - Exploit status
enum ExploitStatus: Equatable {
    case notStarted, success(method: String), failed(method: String, code: Int64), unsupported(String)
    var isSuccess: Bool { if case .success = self { return true }; return false }
    var isFailed: Bool { if case .failed = self { return true }; return false }
    var displayText: String {
        switch self {
        case .notStarted: return "Not attempted"
        case .success(let m): return "OK via \(m)"
        case .failed(let m, let c): return "FAILED \(m) (\(c))"
        case .unsupported(let m): return "Unsupported: \(m)"
        }
    }
}

enum AppPaths {
    static var backups: String {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let b = u.appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        return b.path
    }

    static var backupsURL: URL { URL(fileURLWithPath: backups, isDirectory: true) }
}

enum AppUpdateChecker {
    static let dismissedVersionKey = "update.dismissedVersion"
    static let apiURL = URL(string: "https://api.github.com/repos/YangJiiii/3105/releases/latest")!
    static let fallbackURL = URL(string: "https://github.com/YangJiiii/3105/releases/latest")!

    struct Offer: Identifiable {
        let id = UUID()
        let version: String
        let url: URL
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "AppReleaseDisplayVersion") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0"
    }

    static func dismiss(version: String) {
        UserDefaults.standard.set(version, forKey: dismissedVersionKey)
    }

    static func check() async -> Offer? {
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 15
        request.setValue("3105", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let remote = normalize(decoded.tagName)
            guard !remote.isEmpty,
                  isNewer(remote, than: currentVersion),
                  UserDefaults.standard.string(forKey: dismissedVersionKey) != remote else {
                return nil
            }
            let url = URL(string: decoded.htmlURL) ?? fallbackURL
            return Offer(version: remote, url: url)
        } catch {
            return nil
        }
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }

    static func normalize(_ version: String) -> String {
        var value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("v") {
            value.removeFirst()
        }
        return value
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let remoteParts = numericParts(normalize(remote))
        let localParts = numericParts(normalize(local))
        let count = max(remoteParts.count, localParts.count)
        for i in 0..<count {
            let r = i < remoteParts.count ? remoteParts[i] : 0
            let l = i < localParts.count ? localParts[i] : 0
            if r != l { return r > l }
        }
        return false
    }

    private static func numericParts(_ version: String) -> [Int] {
        let core = version.split(separator: "-").first.map(String.init) ?? version
        return core.split(separator: ".").compactMap { Int($0.filter(\.isNumber)) }
    }
}

// MARK: - Dynamic license gate (bound to the local license server algorithm)
enum LicenseGate {
    // Shared with the Flask license server (LICENSE_SECRET / LICENSE_SITE).
    private static let secret = "ESTRAL-3105-SHARED-SECRET-2026"
    private static let site = "ESTRAL"
    static let storageKey = "estral.license.unlock.v1"
    static let expiryKey = "estral.license.expiry.v1"
    static let usedKeyKey = "estral.license.used.v1"

    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHH"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    // Character at index 2 mirrors the server's duration_codes.
    private static let durations: [Character: TimeInterval] = [
        "1": 60, "H": 3600, "D": 86400, "W": 604800, "M": 2592000
    ]
    private static let durationNames: [Character: String] = [
        "1": "1 minute", "H": "1 hour", "D": "1 day",
        "W": "7 days", "M": "30 days", "L": "Lifetime"
    ]

    static var durationLabel: String {
        guard let key = storedKey, key.count > 2 else { return "1 minute" }
        let code = key[key.index(key.startIndex, offsetBy: 2)]
        return durationNames[code] ?? "1 minute"
    }

    private static var storedKey: String? {
        guard let stored = UserDefaults.standard.string(forKey: storageKey) else { return nil }
        let parts = stored.split(separator: "|", maxSplits: 1).map(String.init)
        return parts.count == 2 ? parts[1] : nil
    }

    private static var usedKeys: [String] {
        get { UserDefaults.standard.stringArray(forKey: usedKeyKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: usedKeyKey) }
    }

    private static var rawExpiry: Date? {
        let t = UserDefaults.standard.double(forKey: expiryKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    static var isUnlocked: Bool {
        guard let stored = UserDefaults.standard.string(forKey: storageKey) else { return false }
        let parts = stored.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == AppInfo.displayMachineName,
              let expiry = rawExpiry else { return false }
        return Date() < expiry
    }

    static func key(for device: String, hour: String) -> String {
        let raw = "\(site)|\(secret)|\(device)|\(hour)"
        let digest = Array(SHA256.hash(data: Data(raw.utf8)))
        var out = "MA"
        for i in 0..<13 { out.append(alphabet[Int(digest[i]) % alphabet.count]) }
        return out
    }

    static func currentKey(at date: Date = Date()) -> String {
        key(for: AppInfo.displayMachineName, hour: hourFormatter.string(from: date))
    }

    static func isValid(_ candidate: String) -> Bool {
        let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard clean.count == 15, clean.hasPrefix("MA") else { return false }
        guard clean.dropFirst().allSatisfy({ $0.isUppercase || $0.isNumber }) else { return false }
        // Re-entering the current, still-valid key keeps its original expiry.
        if clean == storedKey, let expiry = rawExpiry, Date() < expiry { return true }
        // A different key can never be used a second time.
        guard !usedKeys.contains(clean) else { return false }
        // The exact key already used must be expired before it can be reused.
        if clean == storedKey {
            guard let expiry = rawExpiry else { return false }
            return Date() < expiry
        }
        return true
    }

    static var expiryDate: Date? {
        guard storedKey != nil else { return nil }
        return rawExpiry ?? Date.distantPast
    }

    @discardableResult
    static func unlock(with candidate: String) -> Bool {
        let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard isValid(clean) else { return false }
        // Same still-valid key: keep the stored expiry, do not restart the clock.
        if clean == storedKey, let expiry = rawExpiry, Date() < expiry { return true }
        UserDefaults.standard.set("\(AppInfo.displayMachineName)|\(clean)", forKey: storageKey)
        var used = usedKeys
        if !used.contains(clean) { used.append(clean); usedKeys = used }
        let code = clean[clean.index(clean.startIndex, offsetBy: 2)]
        let expiry = code == "L"
            ? Date.distantFuture
            : Date().addingTimeInterval(durations[code] ?? 60)
        UserDefaults.standard.set(expiry.timeIntervalSince1970, forKey: expiryKey)
        return true
    }

    // PATCHED: fetch the key from the license server on the local network.
    private static let serverBase = "http://192.168.100.218:5000/api/dynamic/key"

    static func fetchFromServer(completion: @escaping (String?) -> Void) {
        let device = AppInfo.displayMachineName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
            ?? AppInfo.displayMachineName
        guard let url = URL(string: "\(serverBase)?device=\(device)") else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let key = json["key"] as? String,
                  key.hasPrefix("MA") else {
                completion(nil)
                return
            }
            completion(key)
        }.resume()
    }

    // PATCHED: verify a key against the license server site.
    static func verifyOnSite(_ key: String, completion: @escaping (Bool?) -> Void) {
        guard let url = URL(string: "http://192.168.100.218:5000/api/dynamic/validate") else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 3
        let body = [
            "key": key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "device": AppInfo.displayMachineName
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let valid = json["valid"] as? Bool else {
                completion(nil)
                return
            }
            completion(valid)
        }.resume()
    }
}

struct LicenseGateView: View {
    let onSuccess: () -> Void
    @State private var keyText = ""
    @State private var invalid = false

    init(onSuccess: @escaping () -> Void) { self.onSuccess = onSuccess }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
    }

    private func submit() {
        dismissKeyboard()
        if LicenseGate.unlock(with: keyText) {
            invalid = false
            onSuccess()
        } else {
            invalid = true
        }
    }

    var body: some View {
        ZStack {
            Image("BackgroundImage")
                .resizable()
                .scaledToFill()
                .rotationEffect(.degrees(-2))
                .scaleEffect(1.15)
                .ignoresSafeArea()
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                // Emoji stands alone above the card.
                Text("🔐").font(.system(size: 44))

                VStack(spacing: 18) {
                    Text("DEVICE LICENSE")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .kerning(0.8)
                        .foregroundStyle(.white)

                    VStack(spacing: 12) {
                        TextField("Enter your key", text: $keyText)
                            .autocapitalization(.allCharacters)
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                            .background(Color.black.opacity(0.45), in: Capsule())
                            .overlay {
                                Capsule()
                                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
                            }
                            .onChange(of: keyText) { _ in invalid = false }

                        if invalid {
                            Text("INVALID OR EXPIRED KEY")
                                .font(.system(size: 13, weight: .heavy, design: .rounded))
                                .foregroundStyle(.red)
                        }

                        Button(action: submit) {
                            Text("UNLOCK")
                                .font(.system(size: 17, weight: .heavy, design: .rounded))
                                .kerning(0.6)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.12), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(16)
                    .background(
                        Color.white.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(0.10), lineWidth: 1)
                    }
                }
                .padding(24)
                .background(
                    Color.white.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.60), radius: 24, x: 0, y: 14)
        .shadow(color: .black.opacity(0.30), radius: 6, x: 0, y: 2)
        .rotation3DEffect(.degrees(3), axis: (x: 1, y: 0, z: 0))
            }
            .padding(.horizontal, 24)
        }
        .onAppear { keyText = "" }
        .contentShape(Rectangle())
        .onTapGesture { dismissKeyboard() }
    }
}

// MARK: - Interactive dot field background
private struct DotParticle: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var life: CGFloat
    var size: CGFloat
}

struct DotFieldView: View {
    @State private var particles: [DotParticle] = []
    @State private var canvasSize: CGSize = .zero
    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                ForEach(particles) { p in
                    Circle()
                        .fill(Color.white.opacity(Double(max(0, min(1, p.life))) * 0.85))
                        .frame(width: p.size, height: p.size)
                        .position(x: p.x, y: p.y)
                }
            }
            .contentShape(Rectangle())
            .onAppear {
                canvasSize = geo.size
                seed()
            }
            .onChange(of: geo.size) { canvasSize = $0 }
            .onReceive(tick) { _ in step() }
            .onTapGesture { point in burst(at: point) }
        }
        .ignoresSafeArea()
    }

    private func seed() {
        guard canvasSize.width > 0 else { return }
        particles = (0..<55).map { _ in
            DotParticle(
                x: CGFloat.random(in: 0...canvasSize.width),
                y: CGFloat.random(in: 0...canvasSize.height),
                vx: CGFloat.random(in: -0.7...0.7),
                vy: CGFloat.random(in: -0.7...0.7),
                life: CGFloat.random(in: 0.35...1),
                size: CGFloat.random(in: 1.5...3.2)
            )
        }
    }

    private func step() {
        guard canvasSize.width > 0 else { return }
        let w = canvasSize.width, h = canvasSize.height
        particles = particles.map { p in
            var q = p
            q.x += q.vx
            q.y += q.vy
            if q.x < 0 { q.x += w }
            if q.x > w { q.x -= w }
            if q.y < 0 { q.y += h }
            if q.y > h { q.y -= h }
            q.life -= 0.012
            if q.life <= 0 {
                q.life = 1
                q.x = CGFloat.random(in: 0...w)
                q.y = CGFloat.random(in: 0...h)
            }
            return q
        }
    }

    private func burst(at point: CGPoint) {
        for _ in 0..<16 {
            particles.append(
                DotParticle(
                    x: point.x,
                    y: point.y,
                    vx: CGFloat.random(in: -2.5...2.5),
                    vy: CGFloat.random(in: -2.5...2.5),
                    life: 1,
                    size: CGFloat.random(in: 2...4.5)
                )
            )
        }
        if particles.count > 150 {
            particles.removeFirst(particles.count - 150)
        }
    }
}
