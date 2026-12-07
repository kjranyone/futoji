import 'dart:math' as math;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

import 'image_pipeline.dart' show kSaveLongSideCap;

/// 取り込みに失敗したときの例外。[message] はそのまま画面に出す文。
class PdfImportException implements Exception {
  const PdfImportException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// PDF のページを画像にする装置。実装はプラットフォーム側
/// (Android: PdfRenderer / iOS: CGPDFDocument、チャネル `futoji/pdf`)。
/// 1 ページずつ描いて渡すので、ページ数が多くてもメモリが膨らまない。
abstract class PdfRasterizer {
  /// PDF を開いてページ数を返す。開けなければ [PdfImportException]。
  Future<int> open(String path);

  /// ページ [index] (0 起点) の表示向きの大きさ (ポイント = 1/72 インチ)。
  Future<({double width, double height})> pageSize(int index);

  /// ページ [index] を [width] x [height] px で描き、画素を返す
  /// (RGBA、行優先・上の行から、非乗算済み)。
  Future<Uint8List> renderPage(int index, int width, int height);

  /// 閉じて解放する。開いてなければ何もしない。
  Future<void> close();
}

/// 小さなページを拡大しすぎないための解像度の上限 (dpi)。
const int kPdfImportMaxDpi = 300;

/// PDF のページ (表示向きで [widthPt] x [heightPt] ポイント) を保存するときの画素数。
/// 長辺を [longSideCap] に合わせ、小さいページは [maxDpi] までしか拡大しない
/// (A4 は約 220dpi・長辺 2600px、A5 は 300dpi で止まる)。スキャンで保存する画像と同じ解像度。
({int width, int height}) pdfPagePixelSize({
  required double widthPt,
  required double heightPt,
  int longSideCap = kSaveLongSideCap,
  int maxDpi = kPdfImportMaxDpi,
}) {
  if (!(widthPt > 0) || !(heightPt > 0) || !widthPt.isFinite || !heightPt.isFinite) {
    throw const PdfImportException('PDF のページの大きさを読み取れません');
  }
  final long = math.max(widthPt, heightPt);
  final dpi = math.min(maxDpi.toDouble(), longSideCap * 72.0 / long);
  final scale = dpi / 72.0;
  return (
    width: math.max(1, (widthPt * scale).round()),
    height: math.max(1, (heightPt * scale).round()),
  );
}

/// 取り込みの結果。
class PdfImportResult {
  const PdfImportResult({
    required this.pageCount,
    required this.imported,
    required this.cancelled,
  });

  /// PDF のページ数。
  final int pageCount;

  /// 保存できたページ数。
  final int imported;

  /// 途中で中断したか。
  final bool cancelled;
}

/// 開いてある PDF の全ページを先頭から順に画像にし、1 ページごとに [onPage] に渡す。
/// [rasterizer] は [PdfRasterizer.open] で開いたもので、[pageCount] はそのときのページ数。
/// 1 ページずつ描画・保存するので、途中でやめてもそれまでのページは残る (撮影と同じ)。
/// [isCancelled] が true を返したら、次のページから取りやめる。PDF を閉じるのは呼び出し元。
Future<PdfImportResult> importPdfPages({
  required PdfRasterizer rasterizer,
  required int pageCount,
  required Future<void> Function(int index, Uint8List rgba, int width, int height) onPage,
  bool Function()? isCancelled,
  void Function(int done, int total)? onProgress,
}) async {
  var done = 0;
  for (var index = 0; index < pageCount; index++) {
    if (isCancelled?.call() ?? false) {
      return PdfImportResult(pageCount: pageCount, imported: done, cancelled: true);
    }
    final size = await rasterizer.pageSize(index);
    final px = pdfPagePixelSize(widthPt: size.width, heightPt: size.height);
    final rgba = await rasterizer.renderPage(index, px.width, px.height);
    await onPage(index, rgba, px.width, px.height);
    done++;
    onProgress?.call(done, pageCount);
  }
  return PdfImportResult(pageCount: pageCount, imported: done, cancelled: false);
}

/// プラットフォーム側 (PdfRasterizer.kt / AppDelegate.swift) を呼ぶ実装。
///
/// 窓口は次のとおり。
///   `open {path}` → `{pageCount}`
///   `size {index}` → `{width, height}` (表示向き・ポイント)
///   `render {index, width, height}` → RGBA のバイト列
///   `close`
class MethodChannelPdfRasterizer implements PdfRasterizer {
  const MethodChannelPdfRasterizer();

  static const MethodChannel channel = MethodChannel('futoji/pdf');

  @override
  Future<int> open(String path) => _guard(() async {
        final reply = await channel.invokeMapMethod<String, dynamic>(
            'open', <String, Object?>{'path': path});
        final count = reply?['pageCount'];
        if (count is! int || count <= 0) {
          throw const PdfImportException('PDF にページがありません');
        }
        return count;
      });

  @override
  Future<({double width, double height})> pageSize(int index) => _guard(() async {
        final reply = await channel.invokeMapMethod<String, dynamic>(
            'size', <String, Object?>{'index': index});
        final width = (reply?['width'] as num?)?.toDouble();
        final height = (reply?['height'] as num?)?.toDouble();
        if (width == null || height == null) {
          throw const PdfImportException('PDF のページの大きさを読み取れません');
        }
        return (width: width, height: height);
      });

  @override
  Future<Uint8List> renderPage(int index, int width, int height) => _guard(() async {
        final bytes = await channel.invokeMethod<Uint8List>('render', <String, Object?>{
          'index': index,
          'width': width,
          'height': height,
        });
        if (bytes == null) throw const PdfImportException('PDF のページを描画できませんでした');
        return bytes;
      });

  @override
  Future<void> close() async {
    try {
      await channel.invokeMethod<void>('close');
    } catch (e) {
      // 閉じ損ねてもデータには影響しない (プロセスの終了とともに解放される)
      debugPrint('PdfRasterizer.close: $e');
    }
  }

  /// プラットフォーム側のエラーを、画面に出せる文の [PdfImportException] にそろえる。
  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on PdfImportException {
      rethrow;
    } on PlatformException catch (e) {
      debugPrint('PdfRasterizer: ${e.code} ${e.message ?? ''}');
      throw PdfImportException(_messageFor(e.code));
    } on MissingPluginException {
      throw const PdfImportException('この端末では PDF を取り込めません');
    }
  }

  static String _messageFor(String code) {
    switch (code) {
      case 'password':
        return 'パスワードで保護された PDF は取り込めません';
      case 'invalid':
        return 'PDF として読み込めませんでした。ファイルが壊れているか、対応していない形式です';
      case 'notfound':
        return 'PDF ファイルが見つかりませんでした。もう一度選び直してください';
      case 'range':
        return 'PDF のページを描画できませんでした';
      default:
        return 'PDF の読み込みに失敗しました';
    }
  }
}
