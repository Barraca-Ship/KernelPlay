import Foundation
import Observation
import UIKit

/// TV mode over AirPlay / HDMI. When an external display connects, iOS hands the app a
/// dedicated scene (see `KPExternalDisplaySceneDelegate`). While a game runs, that scene shows
/// only the game picture and the iPhone stays as the controller. Outside a game (or for cores
/// that draw their own Metal surface) the window stays hidden and iOS mirrors the phone.
@MainActor
@Observable
public final class ExternalDisplayManager {
    public static let shared = ExternalDisplayManager()

    private static let dedicatedKey = "kp.tv.dedicatedDisplay"

    public private(set) var isConnected = false

    /// Show only the game on the TV (true) or plain screen mirroring (false).
    public var dedicatedEnabled: Bool {
        didSet {
            UserDefaults.standard.set(dedicatedEnabled, forKey: Self.dedicatedKey)
            refresh()
        }
    }

    /// Renderer of the running game; nil outside a game or for direct-Metal cores.
    public var activeRenderer: MetalVideoRenderer? {
        didSet {
            if oldValue !== activeRenderer {
                oldValue?.attachExternal(layer: nil)
                refresh()
            }
        }
    }

    /// True while the TV shows the game picture on its own.
    public var isShowingGameOnTV: Bool {
        isConnected && dedicatedEnabled && activeRenderer != nil
    }

    @ObservationIgnored private weak var window: UIWindow?
    @ObservationIgnored private weak var hostedRenderer: MetalVideoRenderer?

    private init() {
        dedicatedEnabled = UserDefaults.standard.object(forKey: Self.dedicatedKey) as? Bool ?? true
    }

    fileprivate func connect(window: UIWindow) {
        self.window = window
        isConnected = true
        refresh()
    }

    fileprivate func disconnect() {
        hostedRenderer?.attachExternal(layer: nil)
        hostedRenderer = nil
        window = nil
        isConnected = false
    }

    private func refresh() {
        guard let window else { return }
        guard dedicatedEnabled, let renderer = activeRenderer else {
            hostedRenderer?.attachExternal(layer: nil)
            hostedRenderer = nil
            window.isHidden = true
            window.rootViewController = nil
            return
        }
        if hostedRenderer !== renderer {
            hostedRenderer?.attachExternal(layer: nil)
            window.rootViewController = ExternalGameViewController(renderer: renderer)
            hostedRenderer = renderer
        }
        window.isHidden = false
    }
}

/// Full-screen game picture for the external display.
private final class ExternalGameViewController: UIViewController {
    private weak var renderer: MetalVideoRenderer?

    init(renderer: MetalVideoRenderer) {
        self.renderer = renderer
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let surface = MetalRenderContainerView(frame: .zero)
        surface.isUserInteractionEnabled = false
        surface.onLayerAttached = { [weak self] layer in
            self?.renderer?.attachExternal(layer: layer)
        }
        view = surface
    }
}

/// Scene delegate for `UIWindowSceneSessionRoleExternalDisplayNonInteractive` (Info.plist).
@objc(KPExternalDisplaySceneDelegate)
final class KPExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.isHidden = true
        self.window = window
        ExternalDisplayManager.shared.connect(window: window)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalDisplayManager.shared.disconnect()
        window = nil
    }
}
