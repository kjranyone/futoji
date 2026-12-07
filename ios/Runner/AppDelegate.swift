import CoreGraphics
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerOrtBridge(engineBridge.pluginRegistry)
    registerPdfBridge(engineBridge.pluginRegistry)
  }

  /// iOS の ORT は静的リンクで dart:ffi から開けないため、OrtGetApiBase() の
  /// 戻り値アドレスを Dart (lib/services/ort_ffi.dart の preparePlatform) に渡す。
  /// ここで関数を呼ぶことでリンカに ORT を確実に取り込ませる役目もある。
  private func registerOrtBridge(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "OrtBridge") else { return }
    let channel = FlutterMethodChannel(
      name: "futoji/ort", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "apiBase" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Int(bitPattern: OrtGetApiBase()))
    }
  }

  /// PDF の取り込み: ページを画像にして Dart (lib/services/pdf_import.dart) へ渡す。
  /// 窓口は Android 版 (PdfRasterizer.kt) と同じ。
  private func registerPdfBridge(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "PdfRasterizer") else { return }
    let channel = FlutterMethodChannel(
      name: "futoji/pdf", binaryMessenger: registrar.messenger())
    let rasterizer = PdfRasterizer()
    channel.setMethodCallHandler { call, result in
      rasterizer.handle(call, result: result)
    }
  }
}

/// PDF のページを画像にして Dart へ渡す。チャネルは futoji/pdf。
///   open {path} → {pageCount}
///   size {index} → {width, height}   表示向きの大きさ (ポイント)
///   render {index, width, height} → RGBA のバイト列 (行優先・上の行から)
///   close
///
/// 開いた PDF への操作はすべて 1 本のキューの上で順番に行う。ページは Dart から
/// 1 ページずつ要求されるので、ページ数が多くてもメモリが膨らまない。
private final class PdfRasterizer {
  private enum Failure: Error {
    case notfound, password, invalid, closed, range, failed
  }

  /// 開いている PDF。読み書きは queue の上だけ。
  private var document: CGPDFDocument?
  private let queue = DispatchQueue(label: "com.kjranyone.futoji.pdf")

  /// Dart 側 (pdfPagePixelSize) が長辺 2600px に抑えるので、それを超える要求は拒む。
  private static let maxSide = 4096
  private static let maxPixels = 2600 * 2600

  private static func code(_ failure: Failure) -> String {
    switch failure {
    case .notfound: return "notfound"
    case .password: return "password"
    case .invalid: return "invalid"
    case .closed: return "closed"
    case .range: return "range"
    case .failed: return "io"
    }
  }

  private static func int(_ args: [String: Any], _ key: String) -> Int? {
    switch args[key] {
    case let value as Int:
      return value
    case let value as NSNumber:
      return value.intValue
    default:
      return nil
    }
  }

  /// 表示に使う領域 (CropBox、なければ MediaBox) と、表示向き (/Rotate を反映した) の大きさ。
  private static func displayBox(_ page: CGPDFPage) -> (box: CGPDFBox, size: CGSize) {
    var box: CGPDFBox = .cropBox
    var rect = page.getBoxRect(box)
    if rect.isNull || rect.isEmpty {
      box = .mediaBox
      rect = page.getBoxRect(box)
    }
    if page.rotationAngle % 180 != 0 {
      rect = CGRect(x: rect.minX, y: rect.minY, width: rect.height, height: rect.width)
    }
    return (box, rect.size)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard ["open", "size", "render", "close"].contains(call.method) else {
      result(FlutterMethodNotImplemented)
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    queue.async {
      do {
        let value = try self.perform(call.method, args)
        DispatchQueue.main.async { result(value) }
      } catch let failure as Failure {
        DispatchQueue.main.async {
          result(FlutterError(code: Self.code(failure), message: "\(failure)", details: nil))
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "io", message: "\(error)", details: nil))
        }
      }
    }
  }

  private func perform(_ method: String, _ args: [String: Any]) throws -> Any? {
    switch method {
    case "open":
      document = nil
      guard let path = args["path"] as? String, FileManager.default.fileExists(atPath: path) else {
        throw Failure.notfound
      }
      guard let opened = CGPDFDocument(URL(fileURLWithPath: path) as CFURL) else {
        throw Failure.invalid
      }
      // パスワードが要る PDF は、開けても鍵がかかったまま
      guard CGPDFDocumentIsUnlocked(opened) else {
        throw Failure.password
      }
      guard opened.numberOfPages > 0 else {
        throw Failure.invalid
      }
      document = opened
      return ["pageCount": opened.numberOfPages]

    case "size":
      let (_, size) = Self.displayBox(try page(args))
      return ["width": size.width, "height": size.height]

    case "render":
      let pdfPage = try page(args)
      guard let width = Self.int(args, "width"), let height = Self.int(args, "height"),
        width > 0, height > 0, width <= Self.maxSide, height <= Self.maxSide,
        width * height <= Self.maxPixels
      else {
        throw Failure.range
      }
      guard let pixels = render(pdfPage, width: width, height: height) else {
        throw Failure.failed
      }
      return FlutterStandardTypedData(bytes: pixels)

    case "close":
      document = nil
      return nil

    default:
      return nil
    }
  }

  private func page(_ args: [String: Any]) throws -> CGPDFPage {
    guard let document else { throw Failure.closed }
    guard let index = Self.int(args, "index"), let page = document.page(at: index + 1) else {
      throw Failure.range
    }
    return page
  }

  /// ページを白い紙の上に表示向きで描き、RGBA (行優先・上の行から) として返す。
  private func render(_ page: CGPDFPage, width: Int, height: Int) -> Data? {
    var data = Data(count: width * height * 4)
    let drawn = data.withUnsafeMutableBytes { raw -> Bool in
      guard let base = raw.baseAddress,
        let context = CGContext(
          data: base,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else {
        return false
      }
      context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
      // getDrawingTransform は左上が原点の文脈 (UIKit) 向けに /Rotate と上下の反転を
      // 処理するので、先に文脈を上下反転しておく
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      let (box, _) = Self.displayBox(page)
      let target = CGRect(x: 0, y: 0, width: width, height: height)
      context.concatenate(page.getDrawingTransform(box, target, 0, true))
      context.drawPDFPage(page)
      return true
    }
    return drawn ? data : nil
  }
}
