import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../models/music_document.dart';
import '../services/pdf_import.dart';
import '../state/app_state.dart';
import 'dialogs.dart';

/// PDF を選んでブックに取り込む → 完了までの一連の流れ。
///
/// [document] を渡すとそのブックの末尾にページを追加する。省略すると新しいブックとして
/// 取り込む (名前はファイル名。確認のダイアログで変えられる)。
/// 進捗ダイアログで中断できる。中断したときは、それまでに取り込んだページを残す
/// (撮影と同じ。1 ページも無ければ新しいブックは作らない)。
Future<void> promptPdfImport(BuildContext context, {MusicDocument? document}) async {
  final app = context.read<AppState>();
  final PlatformFile? picked;
  try {
    picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const <String>['pdf'],
    );
  } catch (e) {
    debugPrint('pickFile: $e');
    if (context.mounted) showSnackBar(context, 'PDF ファイルを選べませんでした');
    return;
  }
  if (picked == null || !context.mounted) return;

  final rasterizer = const MethodChannelPdfRasterizer();
  // Android・iOS では、選んだファイルのコピーがアプリの一時領域に置かれる。実ファイルを
  // 指していないとき (content:// など) は、ここで一時ファイルに写す。
  final pickedCopy = File(picked.xFile.path);
  File? staged;
  try {
    if (!await pickedCopy.exists()) staged = await _stageCopy(picked);
    if (!context.mounted) return;
    await _importPdfFile(
      context,
      app: app,
      rasterizer: rasterizer,
      source: staged ?? pickedCopy,
      fileName: picked.name,
      document: document,
    );
  } catch (e) {
    // 選んだファイルを読み出せない、など。画面に伝えないまま例外が漏れないようにする
    debugPrint('promptPdfImport: $e');
    if (context.mounted) showSnackBar(context, 'PDF ファイルを読み込めませんでした');
  } finally {
    await rasterizer.close();
    // PDF は大きいことがあるので、一時領域に置かれたコピーはここで消す
    for (final file in <File>[?staged, pickedCopy]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {
        // 消し損ねても OS が一時領域を解放するので握りつぶす
      }
    }
  }
}

/// [source] の PDF を開いて、確認してから取り込む。
Future<void> _importPdfFile(
  BuildContext context, {
  required AppState app,
  required PdfRasterizer rasterizer,
  required File source,
  required String fileName,
  required MusicDocument? document,
}) async {
  final int pageCount;
  try {
    pageCount = await rasterizer.open(source.path);
  } on PdfImportException catch (e) {
    if (context.mounted) showSnackBar(context, e.message);
    return;
  }
  if (!context.mounted) return;

  final title = await _confirmImport(
    context,
    fileName: fileName,
    pageCount: pageCount,
    document: document,
  );
  if (title == null || !context.mounted) return;

  // 新しいブックは、取り込むことが決まってから作る
  final MusicDocument target;
  if (document != null) {
    target = app.documentById(document.id) ?? document;
  } else {
    target = await app.createDocument();
    await app.renameDocument(target, title);
  }
  // 画面が無くなったら取り込まない (作ったばかりの空のブックは消す)
  if (!context.mounted) {
    if (document == null) await app.deleteDocument(target);
    return;
  }

  final progress = ValueNotifier<int>(0);
  final cancel = ValueNotifier<bool>(false);
  var done = 0;
  var result = PdfImportResult(pageCount: pageCount, imported: 0, cancelled: false);
  String? failure;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ImportProgressDialog(
      total: pageCount,
      progress: progress,
      cancel: cancel,
    ),
  );
  try {
    result = await app.importPdf(
      document: target,
      rasterizer: rasterizer,
      pageCount: pageCount,
      isCancelled: () => cancel.value,
      onProgress: (imported, _) {
        done = imported;
        progress.value = imported;
      },
    );
  } catch (e) {
    debugPrint('importPdf: $e');
    failure = e is PdfImportException ? e.message : 'PDF の取り込みに失敗しました';
  }
  if (context.mounted) Navigator.of(context).pop(); // 進捗ダイアログを閉じる
  progress.dispose();
  cancel.dispose();

  // 1 ページも取り込めなかった新しいブックは残さない
  final name = target.title;
  if (document == null && done == 0) await app.deleteDocument(target);

  if (!context.mounted) return;
  final prefix = document == null ? '「$name」に ' : '';
  if (failure != null) {
    showSnackBar(
      context,
      done > 0 ? '$prefix$done ページを取り込みましたが、途中で失敗しました: $failure' : failure,
    );
  } else if (done > 0) {
    showSnackBar(context, '$prefix$done ページを取り込みました${result.cancelled ? ' (中断しました)' : ''}');
  } else {
    showSnackBar(context, '取り込みを中断しました');
  }
}

/// 選んだファイルを実ファイルに写す (content:// など直接読めないとき)。
Future<File> _stageCopy(PlatformFile picked) async {
  final tmp = await getTemporaryDirectory();
  final copy = File('${tmp.path}${Platform.pathSeparator}futoji_pdf_import.pdf');
  final sink = copy.openWrite();
  try {
    await sink.addStream(picked.readAsByteStream());
  } finally {
    await sink.close();
  }
  return copy;
}

/// ファイル名から拡張子を除いたブック名の候補。空なら既定の名前。
String pdfImportTitleFromFileName(String fileName) {
  var name = fileName.trim();
  if (name.toLowerCase().endsWith('.pdf')) {
    name = name.substring(0, name.length - 4).trim();
  }
  return name.isEmpty ? kUntitledBookTitle : name;
}

/// 取り込む前に確認する。新しいブックなら名前も決める。
/// 戻り値は確認したときのブック名、キャンセルなら null。
Future<String?> _confirmImport(
  BuildContext context, {
  required String fileName,
  required int pageCount,
  required MusicDocument? document,
}) {
  final newBook = document == null;
  final controller = TextEditingController(text: pdfImportTitleFromFileName(fileName));
  final theme = Theme.of(context);
  final note = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('PDF を取り込む'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(newBook
              ? '$pageCount ページを新しいブックとして取り込みます。'
              : '「${document.title}」の末尾に $pageCount ページを追加します。'),
          const SizedBox(height: 4),
          Text('PDF の文字や線は画像として保存されます。', style: note),
          if (newBook) ...<Widget>[
            const SizedBox(height: 16),
            TextField(
              controller: controller,
              autofocus: true,
              maxLength: 60,
              decoration: const InputDecoration(labelText: 'ブック名'),
              onSubmitted: (v) => Navigator.of(ctx).pop(v),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('キャンセル'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
          child: Text(newBook ? '取り込む' : '追加'),
        ),
      ],
    ),
  );
}

/// 取り込みの進捗ダイアログ。戻る操作では閉じられず、「中断」で残りのページをやめる。
class _ImportProgressDialog extends StatelessWidget {
  const _ImportProgressDialog({
    required this.total,
    required this.progress,
    required this.cancel,
  });

  final int total;

  /// 保存済みのページ数。
  final ValueNotifier<int> progress;

  /// 中断が指示されたか。
  final ValueNotifier<bool> cancel;

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('PDF を取り込み中…'),
          content: ValueListenableBuilder<int>(
            valueListenable: progress,
            builder: (_, done, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                LinearProgressIndicator(value: done / total),
                const SizedBox(height: 10),
                Text('$done / $total ページ'),
              ],
            ),
          ),
          actions: <Widget>[
            ValueListenableBuilder<bool>(
              valueListenable: cancel,
              builder: (_, requested, _) => TextButton(
                onPressed: requested ? null : () => cancel.value = true,
                child: Text(requested ? '中断しています…' : '中断'),
              ),
            ),
          ],
        ),
      );
}
