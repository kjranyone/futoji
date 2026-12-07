package com.kjranyone.futoji

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException

/**
 * PDF のページを画像にして Dart (lib/services/pdf_import.dart) へ渡す。チャネルは futoji/pdf。
 *   open {path}                   → {pageCount}
 *   size {index}                  → {width, height}   表示向きの大きさ (ポイント)
 *   render {index, width, height} → RGBA のバイト列 (行優先・上の行から・非乗算済み)
 *   close
 *
 * PdfRenderer はスレッド安全ではないので、すべての操作を 1 本のワーカースレッドで順番に
 * 実行する。ページは Dart から 1 ページずつ要求される (先に全部は描かないので、
 * ページ数が多くてもメモリが膨らまない)。
 */
class PdfRasterizer(channel: MethodChannel) : MethodChannel.MethodCallHandler {
    /** Dart にコード付きで伝える失敗。 */
    private class PdfError(val code: String, message: String) : IOException(message)

    private class Session(val renderer: PdfRenderer, val fd: ParcelFileDescriptor) {
        /** 開いたままにするページ (size → render で同じページを 2 回開かないように) */
        var page: PdfRenderer.Page? = null
        var pageIndex: Int = -1

        fun close() {
            try {
                page?.close()
            } catch (_: Exception) {
            }
            page = null
            try {
                renderer.close()
            } catch (_: Exception) {
            }
            try {
                fd.close()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        /** Dart 側 (pdfPagePixelSize) が長辺 2600px に抑えるので、それを超える要求は拒む。 */
        const val MAX_SIDE = 4096
        const val MAX_PIXELS = 2600L * 2600L
    }

    private val thread = HandlerThread("futoji-pdf").apply { start() }
    private val worker = Handler(thread.looper)
    private val main = Handler(Looper.getMainLooper())

    /** 開いている PDF。読み書きはワーカースレッド上だけ。 */
    private var session: Session? = null

    init {
        channel.setMethodCallHandler(this)
    }

    /** エンジンが閉じるときに呼ぶ。開いた PDF を閉じて、ワーカースレッドを止める。 */
    fun dispose() {
        worker.post {
            session?.close()
            session = null
        }
        thread.quitSafely()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in setOf("open", "size", "render", "close")) {
            result.notImplemented()
            return
        }
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        worker.post {
            try {
                val value = handle(call.method, args)
                main.post { result.success(value) }
            } catch (e: Throwable) {
                val (code, message) = describe(e)
                main.post { result.error(code, message, null) }
            }
        }
    }

    private fun handle(method: String, args: Map<*, *>): Any? {
        when (method) {
            "open" -> {
                session?.close()
                session = null
                val path = args["path"] as? String ?: throw PdfError("notfound", "path is required")
                val fd = try {
                    ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
                } catch (e: FileNotFoundException) {
                    throw PdfError("notfound", e.message ?: "file not found")
                }
                val renderer = try {
                    PdfRenderer(fd)
                } catch (e: SecurityException) {
                    // パスワードが要る PDF
                    fd.close()
                    throw PdfError("password", e.message ?: "password required")
                } catch (e: IOException) {
                    fd.close()
                    throw PdfError("invalid", e.message ?: "cannot open PDF")
                } catch (e: Throwable) {
                    fd.close()
                    throw e
                }
                val opened = Session(renderer, fd)
                session = opened
                val count = renderer.pageCount
                if (count <= 0) {
                    opened.close()
                    session = null
                    throw PdfError("invalid", "no pages")
                }
                return mapOf("pageCount" to count)
            }
            "size" -> {
                val page = page(args)
                return mapOf("width" to page.width, "height" to page.height)
            }
            "render" -> {
                val page = page(args)
                val width = int(args, "width")
                val height = int(args, "height")
                if (width <= 0 || height <= 0 || width > MAX_SIDE || height > MAX_SIDE ||
                    width.toLong() * height > MAX_PIXELS
                ) {
                    throw PdfError("range", "unsupported bitmap size ${width}x${height}")
                }
                val pageWidth = page.width
                val pageHeight = page.height
                if (pageWidth <= 0 || pageHeight <= 0) throw PdfError("invalid", "empty page")

                val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                try {
                    // 紙の外側・透明な部分は白い紙にする
                    bitmap.eraseColor(Color.WHITE)
                    // ページ座標 (ポイント) → ビットマップの画素。表示向きは PdfRenderer が
                    // 反映してくれている (getWidth / getHeight も表示向き)。
                    val transform = Matrix().apply {
                        setScale(width / pageWidth.toFloat(), height / pageHeight.toFloat())
                    }
                    page.render(bitmap, null, transform, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)

                    // getPixels は Color の ARGB (非乗算済み) で返すので、端末のバイト順
                    // (ARM は RGBA、x86 は BGRA) に依存しない
                    val colors = IntArray(width * height)
                    bitmap.getPixels(colors, 0, width, 0, 0, width, height)
                    val out = ByteArray(colors.size * 4)
                    var i = 0
                    for (c in colors) {
                        out[i++] = (c shr 16 and 0xFF).toByte()
                        out[i++] = (c shr 8 and 0xFF).toByte()
                        out[i++] = (c and 0xFF).toByte()
                        out[i++] = (c ushr 24).toByte()
                    }
                    return out
                } finally {
                    bitmap.recycle()
                }
            }
            "close" -> {
                session?.close()
                session = null
                return null
            }
            else -> return null
        }
    }

    /** ページを返す (直前に返したページと同じなら、開いたままのものを使う)。 */
    private fun page(args: Map<*, *>): PdfRenderer.Page {
        val s = session ?: throw PdfError("closed", "PDF is not open")
        val index = int(args, "index")
        s.page?.let { if (s.pageIndex == index) return it }
        try {
            s.page?.close()
        } catch (_: Exception) {
        }
        s.page = null
        val page = try {
            s.renderer.openPage(index)
        } catch (e: IOException) {
            throw PdfError("invalid", e.message ?: "cannot open page $index")
        } catch (e: IllegalStateException) {
            throw PdfError("closed", e.message ?: "PDF is closed")
        } catch (e: RuntimeException) {
            throw PdfError("range", e.message ?: "bad page index $index")
        }
        s.page = page
        s.pageIndex = index
        return page
    }

    private fun int(args: Map<*, *>, key: String): Int =
        (args[key] as? Number)?.toInt() ?: throw PdfError("range", "$key is required")

    /** 例外を Dart に伝えるコードと説明にまとめる。 */
    private fun describe(e: Throwable): Pair<String, String> = when (e) {
        is PdfError -> e.code to (e.message ?: "")
        is SecurityException -> "password" to (e.message ?: "password required")
        is FileNotFoundException -> "notfound" to (e.message ?: "file not found")
        is IOException -> "invalid" to (e.message ?: "cannot read PDF")
        else -> "io" to (e.message ?: e.javaClass.simpleName)
    }
}
