// PDF 取り込みの一連の流れ (ホームの「PDF を取り込む」→ 新しいブック、
// ブックのメニュー → 末尾に追加) を、ファイル選択・PDF の描画・WebP エンコードを
// 偽物に差し替えて実際の画面で検証する。
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:futoji/models/adapters.dart';
import 'package:futoji/models/music_document.dart';
import 'package:futoji/models/music_page.dart';
import 'package:futoji/screens/document_screen.dart';
import 'package:futoji/screens/home_screen.dart';
import 'package:futoji/services/db_service.dart';
import 'package:futoji/services/pdf_import.dart';
import 'package:futoji/services/storage.dart';
import 'package:futoji/state/app_state.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:provider/provider.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

/// ファイル選択の差し替え。Android・iOS と同じく、ローカルの実ファイルを指す選択結果を返す。
class _FakePicker extends FilePickerPlatform with MockPlatformInterfaceMixin {
  _FakePicker(this.file);

  PlatformFile? file;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async =>
      file;
}

/// 選択結果 1 つ。[path] にある実ファイルを指す。
final class _PickedFile extends PlatformFile {
  _PickedFile(this.path);

  @override
  final String path;

  @override
  String get name => path.split(RegExp(r'[\\/]')).last;

  @override
  Uri get uri => Uri.file(path);

  @override
  XFile get xFile => XFile(path);

  @override
  int? lengthSync() => File(path).lengthSync();

  @override
  Future<int?> length() async => File(path).length();

  @override
  Future<Uint8List> readAsBytes() => File(path).readAsBytes();

  @override
  Stream<Uint8List> readAsByteStream() => File(path).openRead().map(Uint8List.fromList);
}

/// WebP エンコードを素通りさせる (保存されたファイルは BMP のまま残る)。
class _PassthroughCompress extends FlutterImageCompressPlatform {
  final FlutterImageCompressValidator _validator =
      FlutterImageCompressValidator(const MethodChannel('futoji_test/unused'));

  @override
  FlutterImageCompressValidator get validator => _validator;

  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async =>
      image;

  @override
  Future<void> showNativeLog(bool value) async {}

  @override
  void ignoreCheckSupportPlatform(bool value) {}

  @override
  Future<Uint8List?> compressWithFile(String path,
          {int minWidth = 1920,
          int minHeight = 1080,
          int inSampleSize = 1,
          int quality = 95,
          int rotate = 0,
          bool autoCorrectionAngle = true,
          CompressFormat format = CompressFormat.jpeg,
          bool keepExif = false,
          int numberOfRetries = 5}) =>
      throw UnimplementedError();

  @override
  Future<XFile?> compressAndGetFile(String path, String targetPath,
          {int minWidth = 1920,
          int minHeight = 1080,
          int inSampleSize = 1,
          int quality = 95,
          int rotate = 0,
          bool autoCorrectionAngle = true,
          CompressFormat format = CompressFormat.jpeg,
          bool keepExif = false,
          int numberOfRetries = 5}) =>
      throw UnimplementedError();

  @override
  Future<Uint8List?> compressAssetImage(String assetName,
          {int minWidth = 1920,
          int minHeight = 1080,
          int quality = 95,
          int rotate = 0,
          bool autoCorrectionAngle = true,
          CompressFormat format = CompressFormat.jpeg,
          bool keepExif = false}) =>
      throw UnimplementedError();
}

/// 本体もサムネイルも失敗するエンコーダ。サムネイル (先に投げる方) は少し遅れて失敗する。
class _FailingCompress extends _PassthroughCompress {
  int _calls = 0;

  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async {
    if (_calls++ == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      throw StateError('thumb encode failed');
    }
    throw StateError('full encode failed');
  }
}

/// 実ファイルを指さず、読み出しも失敗する選択結果 (開けない content:// など)。
final class _UnreadableFile extends PlatformFile {
  @override
  String get name => '読めない.pdf';

  @override
  Uri get uri => Uri.parse('content://unreachable/readable.pdf');

  @override
  XFile get xFile => XFile('content://unreachable/readable.pdf');

  @override
  int? lengthSync() => null;

  @override
  Future<int?> length() async => null;

  @override
  Future<Uint8List> readAsBytes() async => throw StateError('unreadable');

  @override
  Stream<Uint8List> readAsByteStream() => Stream<Uint8List>.error(StateError('unreadable'));
}

/// 一色で塗った RGBA の画素。
Uint8List _solid((int, int, int) rgb, int width, int height) {
  final out = Uint8List(width * height * 4);
  for (int i = 0; i < width * height; i++) {
    out[i * 4] = rgb.$1;
    out[i * 4 + 1] = rgb.$2;
    out[i * 4 + 2] = rgb.$3;
    out[i * 4 + 3] = 255;
  }
  return out;
}

/// プラットフォーム側 (futoji/pdf) の偽物。ページは 60 x 84 ポイント (小さいので
/// 300dpi で描く = 250 x 350 px)。1 ページ目は赤、それ以外は青。
/// [holdFirstPage] を渡すと、1 ページ目の大きさを聞かれたときにそれが完了するまで待つ。
/// [failRenderAt] のページを描くときは失敗する。[failOpenWith] を渡すと開くときに失敗する。
void _mockPdfChannel({
  int pageCount = 3,
  Completer<void>? holdFirstPage,
  int? failRenderAt,
  String? failOpenWith,
  List<String>? log,
}) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(MethodChannelPdfRasterizer.channel, (call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const <String, Object?>{};
    final index = args['index'] as int?;
    log?.add(call.method);
    switch (call.method) {
      case 'open':
        if (failOpenWith != null) throw PlatformException(code: failOpenWith);
        return <String, Object?>{'pageCount': pageCount};
      case 'size':
        if (holdFirstPage != null && index == 0) await holdFirstPage.future;
        return <String, Object?>{'width': 60, 'height': 84};
      case 'render':
        if (index == failRenderAt) throw PlatformException(code: 'io');
        return _solid(
          index == 0 ? (230, 30, 30) : (30, 30, 230),
          args['width'] as int,
          args['height'] as int,
        );
      case 'close':
        return null;
      default:
        return null;
    }
  });
}

void main() {
  late Directory root;
  late AppState app;
  late File pdf;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('futoji_pdf_import_flow');
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    // AppPaths は late final なのでテスト全体で 1 回だけ初期化する
    await AppPaths.init();
    await Directory('${root.path}/tmp').create();
    Hive.init('${root.path}/hive');
    Hive.registerAdapter(MusicDocumentAdapter());
    Hive.registerAdapter(MusicPageAdapter());
  });

  setUp(() async {
    await Hive.openBox<MusicDocument>('documents');
    await Hive.openBox<MusicPage>('pages');
    pdf = File('${root.path}/テスト曲集.pdf')..writeAsStringSync('%PDF-1.4 dummy');
    FilePickerPlatform.instance = _FakePicker(_PickedFile(pdf.path));
    FlutterImageCompressPlatform.instance = _PassthroughCompress();
    app = AppState();
    await app.refreshDocuments();
  });

  /// 前のテストの画像ファイルを消す。表示中で掴まれているものは諦める。
  void deleteSavedImages() {
    for (final dir in <String>[AppPaths.imagesDir, AppPaths.thumbsDir]) {
      for (final f in Directory(dir).listSync()) {
        try {
          f.deleteSync();
        } on FileSystemException {
          // 握りつぶす
        }
      }
    }
  }

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannelPdfRasterizer.channel, null);
    // 次のテストにブックやページを持ち越さない
    await DbService.documents.clear();
    await DbService.pages.clear();
    await Hive.close();
    deleteSavedImages();
  });

  tearDownAll(() async {
    // 画像を読み込み中のテストがファイルを掴んでいることがあるので、消せなくても気にしない
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // 握りつぶす (一時ディレクトリなので OS が片付ける)
    }
  });

  List<MusicPage> savedPages() => DbService.pages.values.toList()
    ..sort((a, b) => a.index.compareTo(b.index));

  Future<void> pumpHome(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() => tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
          value: app,
          child: const MaterialApp(home: HomeScreen()),
        )));
    await tester.pump();
  }

  /// 実 I/O (isolate での保存・Hive) が終わるまで、実時間と描画の時間を少しずつ進める。
  Future<void> pumpUntil(WidgetTester tester, bool Function() ready, {String? reason}) async {
    for (int i = 0; i < 600 && !ready(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(ready(), isTrue, reason: reason ?? '時間内に完了しませんでした');
  }

  /// アプリ側の非同期処理が実時間で進むよう、runAsync の中でタップする。
  Future<void> tap(WidgetTester tester, Finder finder) =>
      tester.runAsync(() => tester.tap(finder));

  /// このファイルのテストは実 I/O を伴うので、止まったときに早く気づけるよう時間を決めておく。
  void importTest(String description, WidgetTesterCallback body) =>
      testWidgets(description, body, timeout: const Timeout(Duration(seconds: 90)));

  bool shown(String text) => find.text(text).evaluate().isNotEmpty;
  bool dialogGone() => find.byType(AlertDialog).evaluate().isEmpty;

  /// PDF が閉じられた (＝ 流れが最後まで終わった) か。[log] は偽物の描画装置が受けた呼び出し。
  bool closed(List<String> log) => log.isNotEmpty && log.last == 'close';

  importTest('ホームから: 確認して新しいブックとして全ページを取り込む', (tester) async {
    final log = <String>[];
    _mockPdfChannel(log: log);
    await pumpHome(tester);
    expect(shown('楽譜やプリントをスキャンして保存'), isTrue);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));

    // 確認の前にはブックを作らない。開くのは 1 回きり
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'テスト曲集');
    expect(DbService.documents.isEmpty, isTrue);
    expect(log, <String>['open']);

    await tap(tester, find.text('取り込む'));
    await pumpUntil(tester, () => shown('「テスト曲集」に 3 ページを取り込みました'));

    final docs = DbService.documents.values.toList();
    expect(docs, hasLength(1));
    expect(docs.single.title, 'テスト曲集');
    expect(docs.single.pageCount, 3);

    final pages = savedPages();
    expect(pages.map((p) => p.index), <int>[0, 1, 2]);
    expect((pages.first.width, pages.first.height), (250, 350));
    // 1 ページずつ「大きさを聞いて → 描いて」を繰り返し、最後に閉じる
    expect(log, <String>[
      'open', //
      'size', 'render', 'size', 'render', 'size', 'render',
      'close',
    ]);
    for (final p in pages) {
      expect(File(p.imagePath).existsSync(), isTrue, reason: '本文 ${p.id}');
      expect(File(p.thumbPath).existsSync(), isTrue, reason: 'サムネイル ${p.id}');
      expect(p.imagePath, AppPaths.imagePathFor(p.id));
      expect(p.thumbPath, AppPaths.thumbPathFor(p.id));
    }

    // 透き通った部分は白い紙に乗る。ここでは赤いページが RGB として残っていること
    final first = img.decodeBmp(File(pages.first.imagePath).readAsBytesSync())!;
    expect((first.width, first.height), (250, 350));
    final c = first.getPixel(10, 10);
    expect([c.r, c.g, c.b], [230, 30, 30]);
    final second = img.decodeBmp(File(pages[1].imagePath).readAsBytesSync())!;
    expect(second.getPixel(10, 10).b, 230);
    // サムネイルは長辺 420px に収まる大きさまで縮む (250x350 はそのまま)
    final thumb = img.decodeBmp(File(pages.first.thumbPath).readAsBytesSync())!;
    expect((thumb.width, thumb.height), (250, 350));

    // 読み終えた PDF のコピーは残さない (流れの後始末で消えるので、消えるまで待つ)
    await pumpUntil(tester, () => !pdf.existsSync());
  });

  importTest('ブックのメニューから: 既存ページの末尾に追加し、表紙は変えない', (tester) async {
    _mockPdfChannel();
    final doc = MusicDocument(
        id: 'doc', title: '既存のブック', createdAt: 1, updatedAt: 1, pageCount: 1,
        coverThumbPath: 'thumb-A');
    // Hive への書き込みは実 I/O なので、実時間が進む runAsync の中で行う
    await tester.runAsync(() async {
      await DbService.documents.put(doc.id, doc);
      await DbService.pages.put(
          'A',
          MusicPage(
              id: 'A',
              documentId: 'doc',
              index: 0,
              imagePath: 'image-A',
              thumbPath: 'thumb-A',
              width: 10,
              height: 14,
              updatedAt: 1));
      await app.refreshDocuments();
    });

    await tester.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() => tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
          value: app,
          child: MaterialApp(home: DocumentScreen(document: doc)),
        )));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('メニュー'));
    await tester.pumpAndSettle();

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('「既存のブック」の末尾に 3 ページを追加します。'));
    expect(find.byType(TextField), findsNothing, reason: '既存のブックでは名前を聞かない');

    await tap(tester, find.text('追加'));
    await pumpUntil(tester, () => shown('3 ページを取り込みました'));

    final saved = DbService.documents.get('doc')!;
    expect(DbService.documents.values, hasLength(1), reason: '新しいブックは作らない');
    expect(saved.pageCount, 4);
    expect(saved.coverThumbPath, 'thumb-A');
    final pages = savedPages();
    expect(pages, hasLength(4));
    expect(pages.first.id, 'A');
    expect(pages.first.imagePath, 'image-A');
    expect(pages.map((p) => p.index), <int>[0, 1, 2, 3]);
    expect(pages.skip(1).map((p) => p.documentId), everyElement('doc'));
    expect(pages.skip(1).every((p) => File(p.imagePath).existsSync()), isTrue);
  });

  importTest('中断すると、取り込み済みのページだけを残す', (tester) async {
    final gate = Completer<void>();
    final log = <String>[];
    _mockPdfChannel(holdFirstPage: gate, log: log);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));
    await tap(tester, find.text('取り込む'));
    await pumpUntil(tester, () => shown('PDF を取り込み中…'));

    // 1 ページ目の描画を待っている間に中断を指示する
    await tap(tester, find.text('中断'));
    await tester.pump();
    expect(shown('中断しています…'), isTrue);
    gate.complete();
    await pumpUntil(tester, () => shown('「テスト曲集」に 1 ページを取り込みました (中断しました)'));
    await pumpUntil(tester, dialogGone);

    // 1 ページ目だけが残り、2 ページ目以降は描かれない
    final pages = savedPages();
    expect(pages, hasLength(1));
    expect(DbService.documents.get(pages.single.documentId)!.pageCount, 1);
    expect(log.where((m) => m == 'render'), hasLength(1));
    await pumpUntil(tester, () => !pdf.existsSync());
  });

  importTest('1 ページ目で失敗したら、新しいブックは残さない', (tester) async {
    _mockPdfChannel(failRenderAt: 0);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));
    await tap(tester, find.text('取り込む'));
    await pumpUntil(tester, () => shown('PDF の読み込みに失敗しました'));
    await pumpUntil(tester, dialogGone);

    expect(DbService.documents.isEmpty, isTrue);
    expect(savedPages(), isEmpty);
  });

  importTest('途中で失敗したら、残ったページ数と失敗を伝える', (tester) async {
    _mockPdfChannel(failRenderAt: 1);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));
    await tap(tester, find.text('取り込む'));
    await pumpUntil(tester,
        () => shown('「テスト曲集」に 1 ページを取り込みましたが、途中で失敗しました: PDF の読み込みに失敗しました'));

    final pages = savedPages();
    expect(pages, hasLength(1));
    expect(DbService.documents.get(pages.single.documentId)!.pageCount, 1);
  });

  importTest('パスワード付きの PDF は文言を出し、ブックは作らない', (tester) async {
    final log = <String>[];
    _mockPdfChannel(failOpenWith: 'password', log: log);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('パスワードで保護された PDF は取り込めません'));
    await pumpUntil(tester, () => closed(log));

    expect(dialogGone(), isTrue);
    expect(DbService.documents.isEmpty, isTrue);
    expect(log, <String>['open', 'close']);
    await pumpUntil(tester, () => !pdf.existsSync(), reason: '失敗しても PDF のコピーは消す');
  });

  importTest('確認でキャンセルしたら取り込まず、PDF を閉じてコピーも消す', (tester) async {
    final log = <String>[];
    _mockPdfChannel(log: log);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));
    await tap(tester, find.text('キャンセル'));
    await pumpUntil(tester, dialogGone);
    await pumpUntil(tester, () => closed(log));

    expect(DbService.documents.isEmpty, isTrue);
    expect(log, <String>['open', 'close']);
    await pumpUntil(tester, () => !pdf.existsSync());
  });

  importTest('選んだファイルを読み出せなければ文言を出し、何もしない', (tester) async {
    final log = <String>[];
    _mockPdfChannel(log: log);
    FilePickerPlatform.instance = _FakePicker(_UnreadableFile());
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('PDF ファイルを読み込めませんでした'));

    expect(dialogGone(), isTrue);
    expect(DbService.documents.isEmpty, isTrue);
    expect(log, isNot(contains('open')), reason: 'PDF を開く前に止まる');
  });

  importTest('保存 (WebP エンコード) に失敗したら文言を出し、新しいブックは残さない', (tester) async {
    _mockPdfChannel();
    FlutterImageCompressPlatform.instance = _FailingCompress();
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await pumpUntil(tester, () => shown('3 ページを新しいブックとして取り込みます。'));
    await tap(tester, find.text('取り込む'));
    await pumpUntil(tester, () => shown('PDF の取り込みに失敗しました'));
    await pumpUntil(tester, dialogGone);
    // サムネイル側の失敗は本体のあとに届く。未処理の例外にならないことを確かめるために待つ
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();

    expect(DbService.documents.isEmpty, isTrue);
    expect(savedPages(), isEmpty);
  });

  importTest('ファイル選択をキャンセルしたら何もしない', (tester) async {
    final log = <String>[];
    _mockPdfChannel(log: log);
    FilePickerPlatform.instance = _FakePicker(null);
    await pumpHome(tester);

    await tap(tester, find.text('PDF を取り込む'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();

    expect(dialogGone(), isTrue);
    expect(DbService.documents.isEmpty, isTrue);
    expect(log, isEmpty);
    expect(pdf.existsSync(), isTrue, reason: '選ばれていないので触らない');
  });
}
