package nl.niek.doorbellcompanion

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import org.json.JSONObject

/** The picker and native calls use the same bundled Home Assistant icons, even offline. */
internal object MaterialDesignIcons {
    private var glyphs: JSONObject? = null
    private var font: Typeface? = null

    // A cold incoming call can start before the Flutter engine is initialised.
    private const val ASSETS = "flutter_assets/assets/fonts"

    fun glyph(context: Context, name: String?): String? {
        if (name == null || !name.startsWith("mdi:")) return null
        val index = glyphs ?: context.assets.open("$ASSETS/mdi.json").bufferedReader().use {
            JSONObject(it.readText()).also { map -> glyphs = map }
        }
        return index.optNonBlankString(name)
    }

    fun drawable(context: Context, name: String?, size: Int): BitmapDrawable? {
        val glyph = glyph(context, name) ?: return null
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = font ?: Typeface.createFromAsset(context.assets, "$ASSETS/materialdesignicons-webfont.ttf")
                .also { font = it }
            textSize = size.toFloat()
            textAlign = Paint.Align.CENTER
            color = Color.WHITE
        }
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val baseline = (size - paint.ascent() - paint.descent()) / 2f
        Canvas(bitmap).drawText(glyph, size / 2f, baseline, paint)
        return BitmapDrawable(context.resources, bitmap)
    }
}
