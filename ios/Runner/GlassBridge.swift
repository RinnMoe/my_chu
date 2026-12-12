import Flutter
import UIKit

/// Native iOS 26+ Liquid Glass backdrop exposed to Flutter.
///
/// The Dart side keeps all component semantics; this bridge renders only the
/// material: a `UIGlassEffect` inside a `UIVisualEffectView` hosted through
/// the standard platform-view pipeline. Because the view participates in the
/// native hierarchy, the glass genuinely refracts whatever Flutter renders
/// behind it — including other platform views such as the campus map.
///
/// Below iOS 26 the Dart side never registers this channel and falls back to
/// the shared shader material instead.
@available(iOS 26.0, *)
final class MyCHUGlassPlugin: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let factory = MyCHUGlassViewFactory(messenger: registrar.messenger())
    registrar.register(factory, withId: "mychu/glass")
  }
}

@available(iOS 26.0, *)
final class MyCHUGlassViewFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments arguments: Any?
  ) -> FlutterPlatformView {
    MyCHUGlassPlatformView(
      frame: frame,
      viewIdentifier: viewId,
      arguments: arguments,
      binaryMessenger: messenger
    )
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

@available(iOS 26.0, *)
final class MyCHUGlassPlatformView: NSObject, FlutterPlatformView {
  /// `shape` values mirror the Dart `_NativeGlassShape` encoder.
  private enum Shape: String {
    case capsule
    case rounded
    case superellipse
  }

  private let effectView = UIVisualEffectView(effect: UIGlassEffect())
  private var shape: Shape = .rounded
  private var cornerRadius: CGFloat = 22

  init(
    frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments arguments: Any?,
    binaryMessenger messenger: FlutterBinaryMessenger
  ) {
    super.init()
    if let params = arguments as? [String: Any] {
      if let radius = params["cornerRadius"] as? NSNumber {
        cornerRadius = CGFloat(radius.doubleValue)
      }
      if let raw = params["shape"] as? String, let parsed = Shape(rawValue: raw) {
        shape = parsed
      }
      if let interactive = params["interactive"] as? Bool {
        // `UIGlassEffect` responds to touches with the system press glow when
        // interactive; passive backdrops stay inert so Flutter owns gestures.
        (effectView.effect as? UIGlassEffect)?.isInteractive = interactive
      }
    }
    applyShape(frame: frame)
  }

  func view() -> UIView {
    return effectView
  }

  private func applyShape(frame: CGRect) {
    let view = effectView
    switch shape {
    case .capsule:
      // 胶囊：半径由布局高度决定，与 LiquidOval 语义一致。
      view.layer.cornerCurve = .circular
      view.layer.cornerRadius = max(frame.height, 1) / 2
    case .superellipse:
      view.layer.cornerCurve = .continuous
      view.layer.cornerRadius = cornerRadius
    case .rounded:
      view.layer.cornerCurve = .circular
      view.layer.cornerRadius = cornerRadius
    }
    view.clipsToBounds = true
  }
}
