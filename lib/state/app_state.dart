import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../models/crop_result.dart';
import '../models/music_document.dart';
import '../models/music_page.dart';
import '../services/db_service.dart';
import '../services/ids.dart';
import '../services/image_pipeline.dart';
import '../services/pdf_import.dart';
import '../services/storage.dart';

/// アプリ全体の状態 (ブック・ページの CRUD)。
class AppState extends ChangeNotifier {
  final Map<String, List<MusicPage>> _pagesCache = <String, List<MusicPage>>{};

  /// 保存時に色数を自動減色するオプション (楽譜など無彩色寄りの資料で効く)。
  bool reduceColors = false;

  void setReduceColors(bool value) {
    if (reduceColors == value) return;
    reduceColors = value;
    notifyListeners();
  }

  static const String _aiSharpenKey = 'ai_sharpen';

  /// 撮影した紙面を AI でシャープ化してから保存するか (設定画面、端末に保存)。
  bool get aiSharpen =>
      DbService.settings.get(_aiSharpenKey, defaultValue: false) as bool;

  Future<void> setAiSharpen(bool value) async {
    await DbService.settings.put(_aiSharpenKey, value);
    notifyListeners();
  }

  static const String _dewarpKey = 'dewarp_staff';

  /// 五線を手がかりに紙面の曲がり (本のノド付近の反り) を補正して保存するか
  /// (設定画面とカメラ右上、端末に保存)。五線が見つからないページは補正しない。
  bool get dewarp => DbService.settings.get(_dewarpKey, defaultValue: true) as bool;

  Future<void> setDewarp(bool value) async {
    await DbService.settings.put(_dewarpKey, value);
    notifyListeners();
  }

  static const String _continuousFocusKey = 'continuous_focus';

  /// カメラのピントを合わせ続けるか (設定画面、端末に保存)。既定のオフでは、開いたときに
  /// 中央へ一度合わせたあとは固定し、画面をタップした所に合わせ直す
  /// (端末によっては合わせ続けるとピントが行き来して撮りにくいため)。
  bool get continuousFocus =>
      DbService.settings.get(_continuousFocusKey, defaultValue: false) as bool;

  Future<void> setContinuousFocus(bool value) async {
    await DbService.settings.put(_continuousFocusKey, value);
    notifyListeners();
  }

  List<MusicDocument> _documents = <MusicDocument>[];

  /// 更新日の新しい順。
  List<MusicDocument> get documents => List<MusicDocument>.unmodifiable(_documents);

  // -------------------------------------------------------------- documents

  /// 0 ページの空のブックを起動時に掃除する
  /// (カメラ起動中に強制終了/クラッシュした場合の残骸防止)。
  Future<void> cleanupEmptyDocuments() async {
    final empties = DbService.documents.values
        .where((d) => d.pageCount <= 0)
        .toList(growable: false);
    for (final d in empties) {
      await DbService.documents.delete(d.id);
      _pagesCache.remove(d.id);
    }
    if (empties.isNotEmpty) {
      await refreshDocuments();
    }
  }

  Future<void> refreshDocuments() async {
    final list = DbService.documents.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _documents = list;
    notifyListeners();
  }

  /// バックアップの復元などで DB を直接書き換えた後に、キャッシュを捨てて読み直す。
  Future<void> reloadAll() async {
    _pagesCache.clear();
    await repairPageSizes();
    await refreshDocuments();
  }

  /// 縦横が同じ (正方形) と記録されたページについて、画像の実際の大きさを読んで直す。
  /// 1.0.3〜1.0.4 でページを回すと縦横がどちらも元の高さになり、ビューア・PDF で
  /// ページが正方形に歪んでいた (バックアップにも残っている) ための修復。
  /// 本当に正方形のページは画像も正方形なのでそのまま。
  Future<void> repairPageSizes({
    Future<(int, int)?> Function(String path) readSize = _readImageSize,
  }) async {
    final suspects = DbService.pages.values
        .where((p) => p.width > 0 && p.width == p.height && p.imagePath.isNotEmpty)
        .toList(growable: false);
    for (final page in suspects) {
      final size = await readSize(page.imagePath);
      if (size == null || !page.fixSize(size.$1, size.$2)) continue;
      await DbService.pages.put(page.id, page);
      _pagesCache.remove(page.documentId);
    }
  }

  /// 画像ファイルのヘッダから大きさを読む (全体はデコードしない)。読めなければ null。
  static Future<(int, int)?> _readImageSize(String path) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromFilePath(path);
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        final size = (descriptor.width, descriptor.height);
        descriptor.dispose();
        return size;
      } finally {
        buffer.dispose();
      }
    } catch (e) {
      debugPrint('repairPageSizes: $path ($e)');
      return null;
    }
  }

  MusicDocument? documentById(String id) {
    for (final d in _documents) {
      if (d.id == id) return d;
    }
    return DbService.documents.get(id);
  }

  Future<MusicDocument> createDocument() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final doc = MusicDocument(
      id: newId(),
      title: kUntitledBookTitle,
      createdAt: now,
      updatedAt: now,
    );
    await DbService.documents.put(doc.id, doc);
    await refreshDocuments();
    return doc;
  }

  Future<void> renameDocument(MusicDocument doc, String title) async {
    final t = title.trim();
    if (t.isEmpty) return;
    doc.title = t;
    doc.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await DbService.documents.put(doc.id, doc);
    await refreshDocuments();
  }

  Future<void> deleteDocument(MusicDocument doc) async {
    final pages = await pagesOf(doc.id);
    for (final p in pages) {
      await AppPaths.deletePageFiles(p.id, alsoPaths: <String>[p.imagePath, p.thumbPath]);
    }
    await DbService.pages.deleteAll(pages.map((p) => p.id));
    await DbService.documents.delete(doc.id);
    _pagesCache.remove(doc.id);
    await refreshDocuments();
  }

  // ----------------------------------------------------------------- pages

  /// キャッシュ済みなら即座に返す。未ロードなら読み込む。
  Future<List<MusicPage>> pagesOf(String documentId) async {
    final cached = _pagesCache[documentId];
    if (cached != null) return cached;
    return reloadPages(documentId);
  }

  Future<List<MusicPage>> reloadPages(String documentId) async {
    final list = DbService.pages.values
        .where((p) => p.documentId == documentId)
        .toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    _pagesCache[documentId] = list;
    return list;
  }

  List<MusicPage>? cachedPages(String documentId) => _pagesCache[documentId];

  /// 撮影 1 枚を処理してページとして保存する。
  Future<MusicPage> addScannedPage({
    required MusicDocument document,
    required String rawPath,
    required CropResult crop,
  }) async {
    final pages = await pagesOf(document.id);
    final pageId = newId();
    final scan = await ImagePipeline.processAndSave(
      rawFile: File(rawPath),
      cornersNormalized: crop.corners,
      rotationDeg: crop.rotation,
      pageId: pageId,
      // ライブ検出の枠ならフレーム座標なので、本撮影画像への写像を任せる
      liveFrame: crop.frameWidth != null ? crop : null,
      reduceColors: reduceColors,
      aiSharpen: aiSharpen,
      dewarp: dewarp,
    );
    return _appendPage(document, pages, pageId, scan);
  }

  /// すでに画像ができているページ (PDF の取り込みなど) をブックの末尾に保存する。
  /// [rgba] は行優先の RGBA (非乗算済み)。
  Future<MusicPage> addImportedPage({
    required MusicDocument document,
    required Uint8List rgba,
    required int width,
    required int height,
    Future<Uint8List> Function(Uint8List image, int quality)? encodeWebp,
  }) async {
    final pages = await pagesOf(document.id);
    final pageId = newId();
    final scan = await ImagePipeline.saveRenderedPage(
      rgba: rgba,
      width: width,
      height: height,
      pageId: pageId,
      encodeWebp: encodeWebp,
    );
    return _appendPage(document, pages, pageId, scan);
  }

  /// 開いてある PDF をブックの末尾に取り込む (全ページを先頭から順に)。
  /// [rasterizer] はページ数を得るためにすでに開いたもので、閉じるのは呼び出し元。
  /// [isCancelled] が true を返したら次のページから取りやめ、それまでのページは残す。
  /// [onProgress] は 1 ページ保存するごとに (保存済みページ数, 総ページ数) を返す。
  /// [encodeWebp] は主にテスト用の差し替え。
  Future<PdfImportResult> importPdf({
    required MusicDocument document,
    required PdfRasterizer rasterizer,
    required int pageCount,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
    Future<Uint8List> Function(Uint8List image, int quality)? encodeWebp,
  }) =>
      importPdfPages(
        rasterizer: rasterizer,
        pageCount: pageCount,
        isCancelled: isCancelled,
        onProgress: onProgress,
        onPage: (_, rgba, width, height) => addImportedPage(
          document: document,
          rgba: rgba,
          width: width,
          height: height,
          encodeWebp: encodeWebp,
        ),
      );

  /// 保存済みの画像を、ブックの末尾のページとして登録する。
  Future<MusicPage> _appendPage(
    MusicDocument document,
    List<MusicPage> pages,
    String pageId,
    ScanResult scan,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final page = MusicPage(
      id: pageId,
      documentId: document.id,
      index: pages.length,
      imagePath: scan.imageFile.path,
      thumbPath: scan.thumbFile.path,
      width: scan.width,
      height: scan.height,
      updatedAt: now,
    );
    await DbService.pages.put(page.id, page);

    document.pageCount = pages.length + 1;
    document.updatedAt = now;
    document.coverThumbPath ??= scan.thumbFile.path;
    await DbService.documents.put(document.id, document);

    await reloadPages(document.id);
    await refreshDocuments();
    return page;
  }

  /// 並び替えモードの結果をまとめて保存する。[ordered] の順に index を 0..n-1 で振り直し、
  /// 表紙を新しい 1 ページ目にする。
  Future<void> reorderPages(MusicDocument document, List<MusicPage> ordered) async {
    for (int k = 0; k < ordered.length; k++) {
      final p = ordered[k];
      if (p.index != k) {
        p.index = k;
        await DbService.pages.put(p.id, p);
      }
    }
    if (ordered.isNotEmpty) document.coverThumbPath = ordered.first.thumbPath;
    document.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await DbService.documents.put(document.id, document);
    await reloadPages(document.id);
    await refreshDocuments();
  }

  /// ページを delta (-1 / +1) だけ前後に移動し、index を再採番する。
  Future<void> movePage(MusicPage page, int delta) async {
    final pages = await pagesOf(page.documentId);
    final i = pages.indexOf(page);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= pages.length) return;
    final tmp = pages[i].index;
    pages[i].index = pages[j].index;
    pages[j].index = tmp;
    await DbService.pages.put(pages[i].id, pages[i]);
    await DbService.pages.put(pages[j].id, pages[j]);
    // 念のため全ページの index を 0..n-1 に整列
    final list = await reloadPages(page.documentId);
    for (int k = 0; k < list.length; k++) {
      if (list[k].index != k) {
        list[k].index = k;
        await DbService.pages.put(list[k].id, list[k]);
      }
    }
    final sorted = await reloadPages(page.documentId);
    final doc = DbService.documents.get(page.documentId);
    if (doc != null) {
      // 1 ページ目が入れ替わったら表紙も追従させる
      if (sorted.isNotEmpty) doc.coverThumbPath = sorted.first.thumbPath;
      doc.updatedAt = DateTime.now().millisecondsSinceEpoch;
      await DbService.documents.put(doc.id, doc);
    }
    await refreshDocuments();
  }

  /// 手書きメモの保存 (ページオブジェクトの strokes を書き換えてから呼ぶ)。
  Future<void> saveStrokes(MusicPage page) async {
    page.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await DbService.pages.put(page.id, page);
  }

  /// ページメモを保存する (Index 検索の対象)。
  Future<void> setPageNote(MusicPage page, String note) async {
    page.note = note.trim();
    await saveStrokes(page);
  }

  /// ブックのタグを保存する (Index 検索の対象)。
  Future<void> setDocumentTags(MusicDocument doc, List<String> tags) async {
    doc.tags = tags
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toList();
    doc.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await DbService.documents.put(doc.id, doc);
    await refreshDocuments();
  }

  /// ページを 90 度回す ([clockwise] なら右回り)。本文とサムネイルを回して書き直し、
  /// 手書きメモも同じように回す。
  Future<void> rotatePage(MusicPage page, {required bool clockwise}) async {
    final rev = DateTime.now().millisecondsSinceEpoch;
    final angle = clockwise ? 90 : 270;
    final oldImage = page.imagePath;
    final oldThumb = page.thumbPath;
    final image = AppPaths.imagePathFor(page.id, rev);
    final thumb = AppPaths.thumbPathFor(page.id, rev);
    await ImagePipeline.rotateSaved(oldImage, image, angle, quality: 84);
    if (oldThumb.isNotEmpty) {
      await ImagePipeline.rotateSaved(oldThumb, thumb, angle, quality: 80);
    }

    page.rotate90(
      clockwise: clockwise,
      imagePath: image,
      thumbPath: oldThumb.isEmpty ? '' : thumb,
      updatedAt: rev,
    );
    await DbService.pages.put(page.id, page);

    final doc = DbService.documents.get(page.documentId);
    if (doc != null && doc.coverThumbPath == oldThumb) {
      doc.coverThumbPath = page.thumbPath;
      await DbService.documents.put(doc.id, doc);
    }
    for (final path in <String>[oldImage, oldThumb]) {
      if (path.isEmpty) continue;
      try {
        await File(path).delete();
      } catch (_) {
        // 消し損ねても表示・データには影響しない
      }
    }
    await reloadPages(page.documentId);
    await refreshDocuments();
  }

  Future<void> deletePage(MusicPage page) async {
    await AppPaths.deletePageFiles(page.id, alsoPaths: <String>[page.imagePath, page.thumbPath]);
    await DbService.pages.delete(page.id);
    final doc = DbService.documents.get(page.documentId);
    final remaining = await reloadPages(page.documentId);
    // 歯抜けになった index を詰める
    for (int i = 0; i < remaining.length; i++) {
      if (remaining[i].index != i) {
        remaining[i].index = i;
        await DbService.pages.put(remaining[i].id, remaining[i]);
      }
    }
    if (doc != null) {
      doc.pageCount = remaining.length;
      doc.updatedAt = DateTime.now().millisecondsSinceEpoch;
      if (remaining.isEmpty) {
        doc.coverThumbPath = null;
      } else {
        doc.coverThumbPath = remaining.first.thumbPath;
      }
      await DbService.documents.put(doc.id, doc);
    }
    await refreshDocuments();
  }
}
