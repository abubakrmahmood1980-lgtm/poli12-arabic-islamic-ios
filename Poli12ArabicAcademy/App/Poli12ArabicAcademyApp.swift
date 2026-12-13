import AVFAudio
import AVFoundation
import SwiftUI
import UIKit

/// Supported visual themes synchronized between the web app and native iOS/iPadOS chrome.
enum AcademyTheme: String, CaseIterable, Equatable {
    case dark
    case light
    case paper

    init(rawTheme: String?) {
        let normalized = rawTheme?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "light":
            self = .light
        case "paper":
            self = .paper
        default:
            self = .dark
        }
    }

    /// SwiftUI color scheme driving both native chrome and status bar appearance.
    var colorScheme: ColorScheme {
        switch self {
        case .dark:
            return .dark
        case .light, .paper:
            return .light
        }
    }

    /// UIKit status bar content style (`.lightContent` for Dark, `.darkContent` for Light & Warm Paper).
    var statusBarStyle: UIStatusBarStyle {
        switch self {
        case .dark:
            return .lightContent
        case .light, .paper:
            return .darkContent
        }
    }

    /// UIKit interface style applied to the embedded WKWebView.
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .dark:
            return .dark
        case .light, .paper:
            return .light
        }
    }

    /// Root SwiftUI background color matching the web canvas on cold start (zero flash).
    var backgroundColor: Color {
        switch self {
        case .dark:
            // #0B1120
            return Color(red: 11.0 / 255.0, green: 17.0 / 255.0, blue: 32.0 / 255.0)
        case .light:
            // #F8FAFC
            return Color(red: 248.0 / 255.0, green: 250.0 / 255.0, blue: 252.0 / 255.0)
        case .paper:
            // #F7F1E3
            return Color(red: 247.0 / 255.0, green: 241.0 / 255.0, blue: 227.0 / 255.0)
        }
    }

    /// Matching UIKit background color for WKWebView and its underlying UIScrollView.
    var uiBackgroundColor: UIColor {
        switch self {
        case .dark:
            return UIColor(red: 11.0 / 255.0, green: 17.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        case .light:
            return UIColor(red: 248.0 / 255.0, green: 250.0 / 255.0, blue: 252.0 / 255.0, alpha: 1.0)
        case .paper:
            return UIColor(red: 247.0 / 255.0, green: 241.0 / 255.0, blue: 227.0 / 255.0, alpha: 1.0)
        }
    }
}

/// Persists the active theme across launches so cold starts match the user's chosen theme immediately.
final class AcademyThemeStore: ObservableObject {
    private static let defaultsKey = "poli12_academy_theme"

    @Published private(set) var theme: AcademyTheme

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.defaultsKey) {
            self.theme = AcademyTheme(rawTheme: saved)
        } else if let fallback = Self.readThemeFromProgressFile() {
            self.theme = AcademyTheme(rawTheme: fallback)
        } else {
            self.theme = .dark
        }
    }

    func applyTheme(_ rawTheme: String?) {
        let resolved = AcademyTheme(rawTheme: rawTheme)
        UserDefaults.standard.set(resolved.rawValue, forKey: Self.defaultsKey)
        if Thread.isMainThread {
            if self.theme != resolved {
                self.theme = resolved
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.theme != resolved else { return }
                self.theme = resolved
            }
        }
    }

    private static func readThemeFromProgressFile() -> String? {
        guard
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else {
            return nil
        }
        let progressURL = documentsURL.appendingPathComponent("poli12-progress.json")
        guard
            let data = try? Data(contentsOf: progressURL),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let prefs = object["prefs"] as? [String: Any], let prefTheme = prefs["theme"] as? String {
            return prefTheme
        }
        return object["theme"] as? String
    }
}

/// Configures AVAudioSession so Quran recitations and Arabic spoken lessons play clearly
/// even when the iPhone hardware Ring/Silent switch is muted.
final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private var interruptionObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard
                let userInfo = notification.userInfo,
                let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                type == .ended
            else {
                return
            }
            self?.configureForOfflinePlayback()
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.configureForOfflinePlayback()
        }
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func configureForOfflinePlayback() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)
        } catch {
            do {
                try session.setCategory(.playback)
                try session.setActive(true)
            } catch {
                // Keep app running gracefully if audio session cannot be activated in Simulator/background
            }
        }
    }
}

@main
struct Poli12ArabicAcademyApp: App {
    @StateObject private var themeStore = AcademyThemeStore()

    init() {
        AudioSessionManager.shared.configureForOfflinePlayback()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(themeStore: themeStore)
        }
    }
}

struct ContentView: View {
    @ObservedObject var themeStore: AcademyThemeStore

    var body: some View {
        ZStack {
            themeStore.theme.backgroundColor
                .ignoresSafeArea()

            AcademyWebView(themeStore: themeStore)
                .ignoresSafeArea()
        }
        .preferredColorScheme(themeStore.theme.colorScheme)
        .animation(.easeInOut(duration: 0.2), value: themeStore.theme)
    }
}
