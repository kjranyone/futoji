// PDF 取り込み: ページの画素数の決め方、RGBA → RGB の詰め替え、1 ページずつ取り込む流れ、
// プラットフォーム側 (futoji/pdf) との窓口とエラーの文言化を検証する。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:futoji/services/image_pipeline.dart' show kSaveLongSideCap;
import 'package:futoji/models/music_document.dart' show kUntitledBookTitle;
import 'package:futoji/services/pdf_import.dart';
import 'package:futoji/services/raster.dart';
import 'package:futoji/widgets/pdf_import_actions.dart' show pdfImportTitleFromFileName;

/// 画面を持たない取り込み装置。ページの大きさ (ポイント) だけを決め打ちにする。
class _FakeRasterizer implements PdfRasterizer {
  _FakeRasterizer({this.sizes = const [(100, 141), (141, 100)]});

  final List<(double, double)> sizes;
  final askedSizes = <int>[];

  /// (ページ, 幅, 高さ) — 描画を要求されたページとその画素数。
  final rendered = <(int, int, int)>[];

  @override
  Future<int> open(String path) async => sizes.length;

  @override
  Future<({double width, double height})> pageSize(int index) async {
    askedSizes.add(index);
    return (width: sizes[index].$1, height: sizes[index].$2);
  }

  @override
  Future<Uint8List> renderPage(int index, int width, int height) async {
    rendered.add((index, width, height));
    return Uint8List(width * height * 4);
  }

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('pdfPagePixelSize', () {
    test('A4 縦は長辺が保存の上限に揃い、縦横比は保つ', () {
      final px = pdfPagePixelSize(widthPt: 595, heightPt: 842);
      expect(px.height, kSaveLongSideCap);
      expect(px.width, closeTo(kSaveLongSideCap * 595 / 842, 1));
    });

    test('横長・A3 でも長辺は上限を超えない', () {
      final landscape = pdfPagePixelSize(widthPt: 842, heightPt: 595);
      expect(landscape.width, kSaveLongSideCap);
      expect(landscape.height, closeTo(kSaveLongSideCap * 595 / 842, 1));
      final a3 = pdfPagePixelSize(widthPt: 842, heightPt: 1191);
      expect(a3.height, kSaveLongSideCap);
      expect(a3.width, closeTo(kSaveLongSideCap * 842 / 1191, 1));
    });

    test('小さいページは 300dpi までしか拡大しない', () {
      // A5 (420 x 595 ポイント) は 300dpi で 1750 x 2479 px (上限の 2600 に届かない)
      final px = pdfPagePixelSize(widthPt: 420, heightPt: 595);
      expect((px.width, px.height), (1750, 2479));
      expect(kPdfImportMaxDpi, 300);
    });

    test('どんな大きさでも長辺が上限を超えず、0 にはならない', () {
      for (final (w, h) in const <(double, double)>[
        (1, 1),
        (0.5, 0.3),
        (2970, 2100), // A2 の 2.5 倍
        (10, 100000),
        (595.276, 841.89),
      ]) {
        final px = pdfPagePixelSize(widthPt: w, heightPt: h);
        expect(px.width, greaterThan(0), reason: '${w}x$h');
        expect(px.height, greaterThan(0), reason: '${w}x$h');
        final long = w >= h ? px.width : px.height;
        expect(long, lessThanOrEqualTo(kSaveLongSideCap), reason: '${w}x$h');
      }
    });

    test('大きさが読み取れないページは取り込めない', () {
      for (final (w, h) in const <(double, double)>[(0, 100), (100, 0), (double.nan, 10)]) {
        expect(() => pdfPagePixelSize(widthPt: w, heightPt: h),
            throwsA(isA<PdfImportException>()), reason: '${w}x$h');
      }
    });
  });

  group('rgbaToRgbOnWhite', () {
    test('不透明な画素はそのまま、透明な画素は白になる', () {
      final rgba = Uint8List.fromList(<int>[
        10, 20, 30, 255, // 不透明 → そのまま
        10, 20, 30, 0, //   透明 → 白
        0, 0, 0, 128, //   半透明の黒 → 灰色
        255, 0, 0, 255,
      ]);
      expect(rgbaToRgbOnWhite(rgba, 2, 2), <int>[
        10, 20, 30, 255, 255, 255, //
        127, 127, 127, 255, 0, 0,
      ]);
    });
  });

  group('importPdfPages', () {
    test('先頭から順に 1 ページずつ渡し、進捗を報告して、最後に閉じる', () async {
      final rasterizer = _FakeRasterizer(sizes: const [(100, 141), (141, 100), (50, 50)]);
      final got = <(int, int, int)>[];
      final progress = <String>[];
      final result = await importPdfPages(
        rasterizer: rasterizer,
        pageCount: rasterizer.sizes.length,
        onPage: (index, _, width, height) async => got.add((index, width, height)),
        onProgress: (done, total) => progress.add('$done/$total'),
      );

      expect(result.imported, 3);
      expect(result.cancelled, isFalse);
      expect(result.pageCount, 3);
      expect(got.map((g) => g.$1), <int>[0, 1, 2]);
      // 小さいページは 300dpi = 4.1667 倍 (100 → 417, 141 → 588)
      expect((got[0].$2, got[0].$3), (417, 588));
      expect((got[1].$2, got[1].$3), (588, 417));
      expect((got[2].$2, got[2].$3), (208, 208));
      expect(progress, <String>['1/3', '2/3', '3/3']);
    });

    test('中断が指示されたら次のページからやめ、それまでのページ数を返す', () async {
      final rasterizer = _FakeRasterizer(sizes: const [(100, 141), (141, 100), (50, 50), (50, 50)]);
      var done = 0;
      final result = await importPdfPages(
        rasterizer: rasterizer,
        pageCount: rasterizer.sizes.length,
        onPage: (_, _, _, _) async => done++,
        isCancelled: () => done >= 2,
      );

      expect(result.cancelled, isTrue);
      expect(result.imported, 2);
      expect(result.pageCount, 4);
      expect(rasterizer.askedSizes, <int>[0, 1]);
      expect(rasterizer.rendered, hasLength(2));
    });

    test('保存に失敗したら例外を伝え、次のページには進まない', () async {
      final rasterizer = _FakeRasterizer();
      await expectLater(
        importPdfPages(
          rasterizer: rasterizer,
          pageCount: rasterizer.sizes.length,
          onPage: (_, _, _, _) async => throw StateError('disk full'),
        ),
        throwsStateError,
      );
      expect(rasterizer.rendered, hasLength(1), reason: '失敗したページで止まる');
    });

    test('ページが無ければ何もしない', () async {
      final rasterizer = _FakeRasterizer();
      var saved = 0;
      final result = await importPdfPages(
        rasterizer: rasterizer,
        pageCount: 0,
        onPage: (_, _, _, _) async => saved++,
      );
      expect(result.imported, 0);
      expect(saved, 0);
      expect(rasterizer.rendered, isEmpty);
    });
  });

  group('MethodChannelPdfRasterizer', () {
    const rasterizer = MethodChannelPdfRasterizer();
    final calls = <MethodCall>[];

    void mock(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannelPdfRasterizer.channel, (call) async {
        calls.add(call);
        return handler(call);
      });
    }

    setUp(calls.clear);
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannelPdfRasterizer.channel, null));

    test('open / size / render / close が決まった引数で呼ばれる', () async {
      mock((call) async {
        switch (call.method) {
          case 'open':
            return <String, Object?>{'pageCount': 7};
          case 'size':
            return <String, Object?>{'width': 595, 'height': 842.5};
          case 'render':
            return Uint8List(4 * 2 * 4);
          default:
            return null;
        }
      });

      expect(await rasterizer.open('/x/a.pdf'), 7);
      final size = await rasterizer.pageSize(3);
      expect(size.width, 595.0);
      expect(size.height, 842.5);
      expect((await rasterizer.renderPage(3, 4, 2)).length, 32);
      await rasterizer.close();

      expect(calls.map((c) => c.method), <String>['open', 'size', 'render', 'close']);
      expect(calls[0].arguments, <String, Object?>{'path': '/x/a.pdf'});
      expect(calls[1].arguments, <String, Object?>{'index': 3});
      expect(calls[2].arguments, <String, Object?>{'index': 3, 'width': 4, 'height': 2});
    });

    test('プラットフォーム側の失敗は、画面に出せる文になる', () async {
      for (final (code, expected) in const <(String, String)>[
        ('password', 'パスワードで保護された PDF は取り込めません'),
        ('invalid', 'PDF として読み込めませんでした。ファイルが壊れているか、対応していない形式です'),
        ('notfound', 'PDF ファイルが見つかりませんでした。もう一度選び直してください'),
        ('range', 'PDF のページを描画できませんでした'),
        ('something-else', 'PDF の読み込みに失敗しました'),
      ]) {
        mock((_) async => throw PlatformException(code: code));
        await expectLater(
          rasterizer.open('/x/a.pdf'),
          throwsA(isA<PdfImportException>().having((e) => e.message, 'message', expected)),
          reason: code,
        );
      }
    });

    test('ページが無ければ失敗、装置が無ければ取り込めないという文言になる', () async {
      mock((_) async => <String, Object?>{'pageCount': 0});
      await expectLater(
        rasterizer.open('/x/a.pdf'),
        throwsA(isA<PdfImportException>().having((e) => e.message, 'message', 'PDF にページがありません')),
      );

      // チャネルに誰もいない (テスト・未対応の端末)
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannelPdfRasterizer.channel, null);
      await expectLater(
        rasterizer.open('/x/a.pdf'),
        throwsA(isA<PdfImportException>().having((e) => e.message, 'message', 'この端末では PDF を取り込めません')),
      );
    });

    test('close は失敗しても例外を出さない', () async {
      mock((_) async => throw PlatformException(code: 'io'));
      await rasterizer.close(); // 例外が出なければよい
    });
  });

  group('pdfImportTitleFromFileName', () {
    test('拡張子を除いた名前。空なら既定の名前', () {
      expect(pdfImportTitleFromFileName('バイオリン曲集.pdf'), 'バイオリン曲集');
      expect(pdfImportTitleFromFileName('スケール練習.PDF '), 'スケール練習');
      expect(pdfImportTitleFromFileName('.pdf'), kUntitledBookTitle);
      expect(pdfImportTitleFromFileName('  '), kUntitledBookTitle);
      expect(pdfImportTitleFromFileName('楽譜'), '楽譜');
    });
  });
}
