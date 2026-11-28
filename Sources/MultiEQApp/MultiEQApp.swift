import AppKit
import MultiEQCore
import SwiftUI

/// メニューバー常駐アプリのエントリポイント。
///
/// Dock には表示しない（Info.plist の LSUIElement = true）。メニューバーのアイコンから
/// 簡易パネルを開き、詳細な編集は「詳細設定」ウィンドウで行う。
@main
struct MultiEQApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanelView()
                .environment(appDelegate.model)
        } label: {
            Image(systemName: appDelegate.model.isRunning ? "slider.vertical.3" : "speaker.slash")
        }
        .menuBarExtraStyle(.window)
    }
}

/// アプリの状態（AppModel）と詳細設定ウィンドウを持つ。
///
/// 詳細設定ウィンドウは SwiftUI の `Window` シーンではなく、ここで NSWindow として管理する。
/// SwiftUI の openWindow はビューの中からしか呼べず、メニューバーのパネルを開いていない状態
/// （= 生きているビューがない状態）で「アプリをもう一度開いた」ときに開く手段がないため。
///
/// メニューバーのアイコンはノッチや他のアイコンに隠れて見えないことがある。そのため
/// 初回起動時と再オープン時（Finder・Spotlight・`open` で起動し直したとき）にウィンドウを開き、
/// アイコンが見えなくても設定画面に辿り着けるようにしている。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) static weak var shared: AppDelegate?

    /// 初回起動か（設定ファイルがまだない）。AppModel が雛形を保存する前に判定する
    private let isFirstLaunch = !FileManager.default.fileExists(atPath: AppConfig.defaultURL.path)
    let model = AppModel()
    private var editorWindow: NSWindow?

    override init() {
        super.init()
        Self.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isFirstLaunch { showEditor() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showEditor()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // タップと集約デバイスを片付けてから終了する（残っても OS が回収するが、明示的に壊しておく）
        model.stop()
    }

    /// 詳細設定ウィンドウを開く（既に開いていれば前面に出す）
    func showEditor() {
        if editorWindow == nil {
            let controller = NSHostingController(rootView: EditorView().environment(model))
            // ツールバーとタイトルを SwiftUI 側（.toolbar）から NSWindow へ橋渡しする
            controller.sceneBridgingOptions = [.toolbars, .title]
            let window = NSWindow(contentViewController: controller)
            window.title = "MultiEQ 詳細設定"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 980, height: 680))
            window.contentMinSize = NSSize(width: 820, height: 560)
            // 閉じても破棄せず、次に開いたときに位置と状態を引き継ぐ
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("MultiEQEditor")
            window.center()
            editorWindow = window
        }
        editorWindow?.makeKeyAndOrderFront(nil)
        NSApplication.bringToFront()
    }
}

extension NSApplication {
    /// LSUIElement のアプリはウィンドウを開いても前面に来ないことがあるので、明示的に前面へ出す
    @MainActor
    static func bringToFront() {
        NSApp.activate()
    }
}
