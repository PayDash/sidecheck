import SwiftUI

/// The apps that live inside the panel. Adding an app = one enum case plus a
/// `fullView` branch — the home screen, dock, and settings pick it up.
enum AppID: String, CaseIterable, Identifiable {
    case monitor
    case clipboard
    case wallpaper
    case awake
    case screenTime
    case tokens
    case music
    case performance
    case settings

    var id: String { rawValue }
}

/// The compact widgets that can occupy a home-screen slot. Battery, network
/// and disk widgets belong to the Monitor app — tapping one opens it.
enum WidgetKind: String, CaseIterable, Identifiable {
    case monitor
    case battery
    case network
    case topProcesses
    case clipboard
    case awake
    case screenTime
    case tokens
    case music
    case listening
    case performance

    var id: String { rawValue }

    var app: AppID {
        switch self {
        case .monitor, .battery, .network, .topProcesses: .monitor
        case .clipboard: .clipboard
        case .awake: .awake
        case .screenTime: .screenTime
        case .tokens: .tokens
        case .music, .listening: .music
        case .performance: .performance
        }
    }

    var name: String {
        switch self {
        case .monitor: "Monitor"
        case .battery: "Battery"
        case .network: "Network"
        case .topProcesses: "Processes"
        case .clipboard: "Clipboard"
        case .awake: "Awake"
        case .screenTime: "Screen Time"
        case .tokens: "Tokens"
        case .music: "Music"
        case .listening: "Listening"
        case .performance: "Performance"
        }
    }

    var symbol: String {
        switch self {
        case .monitor: "waveform.path.ecg"
        case .battery: "battery.75percent"
        case .network: "wifi"
        case .topProcesses: "cpu"
        case .clipboard: "doc.on.clipboard"
        case .awake: "cup.and.saucer.fill"
        case .screenTime: "hourglass"
        case .tokens: "flame.fill"
        case .music: "music.note"
        case .listening: "music.note.list"
        case .performance: "bolt.fill"
        }
    }

    var tint: Color {
        switch self {
        case .monitor: .blue
        case .battery: .green
        case .network: .purple
        case .topProcesses: .mint
        case .clipboard: .pink
        case .awake: .orange
        case .screenTime: .indigo
        case .tokens: .cyan
        case .music: .red
        case .listening: .pink
        case .performance: .yellow
        }
    }

    /// The compact widget shown in a home-screen slot.
    @ViewBuilder
    var homeWidget: some View {
        switch self {
        case .monitor: MonitorHomeWidget()
        case .battery: BatteryHomeWidget()
        case .network: NetworkHomeWidget()
        case .topProcesses: TopProcessesHomeWidget()
        case .clipboard: ClipboardHomeWidget()
        case .awake: AwakeHomeWidget()
        case .screenTime: ScreenTimeHomeWidget()
        case .tokens: TokenHomeWidget()
        case .music: MusicHomeWidget()
        case .listening: ListeningHomeWidget()
        case .performance: PerformanceHomeWidget()
        }
    }

    /// The layout used when the home screen shows a single full-width slot.
    @ViewBuilder
    var wideWidget: some View {
        switch self {
        case .monitor: MonitorWideWidget()
        case .battery: BatteryWideWidget()
        case .clipboard: ClipboardWideWidget()
        case .screenTime: ScreenTimeWideWidget()
        case .tokens: TokenWideWidget()
        case .music: MusicWideWidget()
        case .listening: ListeningWideWidget()
        default: homeWidget
        }
    }
}

struct PanelApp: Identifiable {
    let id: AppID
    let name: String
    let symbol: String
    let tint: Color

    static let registry: [AppID: PanelApp] = [
        .monitor: PanelApp(id: .monitor, name: "Monitor", symbol: "waveform.path.ecg", tint: .blue),
        .clipboard: PanelApp(id: .clipboard, name: "Clipboard", symbol: "doc.on.clipboard", tint: .pink),
        .wallpaper: PanelApp(id: .wallpaper, name: "Wallpaper", symbol: "paintpalette.fill", tint: .teal),
        .awake: PanelApp(id: .awake, name: "Awake", symbol: "cup.and.saucer.fill", tint: .orange),
        .screenTime: PanelApp(id: .screenTime, name: "Screen Time", symbol: "hourglass", tint: .indigo),
        .tokens: PanelApp(id: .tokens, name: "Tokens", symbol: "flame.fill", tint: .cyan),
        .music: PanelApp(id: .music, name: "Music", symbol: "music.note", tint: .red),
        .performance: PanelApp(id: .performance, name: "Performance", symbol: "bolt.fill", tint: .yellow),
        .settings: PanelApp(id: .settings, name: "Settings", symbol: "gearshape.fill", tint: .gray),
    ]

    static func app(_ id: AppID) -> PanelApp { registry[id] ?? registry[.monitor]! }
}

extension AppID {
    /// The full-page app view.
    @ViewBuilder
    var fullView: some View {
        switch self {
        case .monitor: MonitorAppView()
        case .clipboard: ClipboardAppView()
        case .wallpaper: WallpaperAppView()
        case .awake: AwakeAppView()
        case .screenTime: ScreenTimeAppView()
        case .tokens: TokenAppView()
        case .music: MusicAppView()
        case .performance: PerformanceAppView()
        case .settings: SettingsAppView()
        }
    }
}
