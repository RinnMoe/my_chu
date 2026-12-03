package moe.rinn.mychu.desktopwidgets

import androidx.compose.ui.graphics.Color
import androidx.glance.color.ColorProvider
import androidx.glance.unit.ColorProvider

internal data class CoursePaletteSlot(
    val bgLight: Int,
    val fgLight: Int,
    val accentLight: Int,
    val bgDark: Int,
    val fgDark: Int,
    val accentDark: Int,
) {
    fun bgColorProvider(translucent: Boolean = false): ColorProvider {
        val alpha = if (translucent) 0.88f else 1f
        return ColorProvider(
            day = Color(bgLight).copy(alpha = alpha),
            night = Color(bgDark).copy(alpha = alpha),
        )
    }

    fun fgColorProvider(): ColorProvider = ColorProvider(day = Color(fgLight), night = Color(fgDark))

    fun accentColorProvider(): ColorProvider = ColorProvider(day = Color(accentLight), night = Color(accentDark))
}

internal object DesktopWidgetPalette {
    val classic = listOf(
        CoursePaletteSlot(0xFFE3F2FD.toInt(), 0xFF1555A0.toInt(), 0xFF2B76C9.toInt(), 0xFF233D5B.toInt(), 0xFFDCEEFF.toInt(), 0xFF84B8F5.toInt()),
        CoursePaletteSlot(0xFFE0F2F1.toInt(), 0xFF00695C.toInt(), 0xFF1A8C7D.toInt(), 0xFF1E453E.toInt(), 0xFFD6F3EF.toInt(), 0xFF7AD0C2.toInt()),
        CoursePaletteSlot(0xFFFFF3E0.toInt(), 0xFF995000.toInt(), 0xFFC77318.toInt(), 0xFF513A22.toInt(), 0xFFFFE8CC.toInt(), 0xFFF0B473.toInt()),
        CoursePaletteSlot(0xFFF3E5F5.toInt(), 0xFF7B1FA2.toInt(), 0xFF9D42C2.toInt(), 0xFF422D55.toInt(), 0xFFF3DFF9.toInt(), 0xFFD09AE6.toInt()),
        CoursePaletteSlot(0xFFF1F8E9.toInt(), 0xFF456B23.toInt(), 0xFF638E39.toInt(), 0xFF374428.toInt(), 0xFFE9F5D8.toInt(), 0xFFA4CB7D.toInt()),
        CoursePaletteSlot(0xFFE8EAF6.toInt(), 0xFF283593.toInt(), 0xFF4957BA.toInt(), 0xFF2F3557.toInt(), 0xFFE1E5FA.toInt(), 0xFF99A6EE.toInt()),
        CoursePaletteSlot(0xFFFCE4EC.toInt(), 0xFFAD1457.toInt(), 0xFFD13A7A.toInt(), 0xFF542B3F.toInt(), 0xFFFCDCE8.toInt(), 0xFFEB8CB4.toInt()),
        CoursePaletteSlot(0xFFE0F7FA.toInt(), 0xFF006775.toInt(), 0xFF1D8C9B.toInt(), 0xFF1E434B.toInt(), 0xFFD8F5FA.toInt(), 0xFF7BCEDB.toInt()),
        CoursePaletteSlot(0xFFFFE8E2.toInt(), 0xFF873F30.toInt(), 0xFFB85B48.toInt(), 0xFF50322D.toInt(), 0xFFFFE2DA.toInt(), 0xFFE59D8D.toInt()),
        CoursePaletteSlot(0xFFFAF2D3.toInt(), 0xFF6B5717.toInt(), 0xFF967B28.toInt(), 0xFF473F24.toInt(), 0xFFFAF0CA.toInt(), 0xFFD4BC6E.toInt()),
        CoursePaletteSlot(0xFFE1EFFA.toInt(), 0xFF285B7C.toInt(), 0xFF3E7CA3.toInt(), 0xFF2B3F50.toInt(), 0xFFDDEEFF.toInt(), 0xFF88B9DB.toInt()),
        CoursePaletteSlot(0xFFF5E5FA.toInt(), 0xFF743583.toInt(), 0xFF9852A8.toInt(), 0xFF462E4E.toInt(), 0xFFF4DFFA.toInt(), 0xFFCE96DB.toInt()),
    )

    val ocean = listOf(
        CoursePaletteSlot(0xFFD4ECFA.toInt(), 0xFF174C6B.toInt(), 0xFF2A6E94.toInt(), 0xFF183B51.toInt(), 0xFFD8EEFB.toInt(), 0xFF7AB9DF.toInt()),
        CoursePaletteSlot(0xFFCFEEE9.toInt(), 0xFF17584C.toInt(), 0xFF287C6C.toInt(), 0xFF163E37.toInt(), 0xFFD4F0EB.toInt(), 0xFF72C7B7.toInt()),
        CoursePaletteSlot(0xFFDCEBDD.toInt(), 0xFF385A39.toInt(), 0xFF517C53.toInt(), 0xFF2A4030.toInt(), 0xFFDFEDE0.toInt(), 0xFF91BD93.toInt()),
        CoursePaletteSlot(0xFFDCE3FA.toInt(), 0xFF374D80.toInt(), 0xFF516CA8.toInt(), 0xFF293858.toInt(), 0xFFDFE6FB.toInt(), 0xFF93ACE4.toInt()),
        CoursePaletteSlot(0xFFCCEAF0.toInt(), 0xFF195B69.toInt(), 0xFF2A7E90.toInt(), 0xFF18404A.toInt(), 0xFFD1ECF2.toInt(), 0xFF75C3D3.toInt()),
        CoursePaletteSlot(0xFFDAEFEA.toInt(), 0xFF345D49.toInt(), 0xFF4B7F66.toInt(), 0xFF26453C.toInt(), 0xFFDEF1EC.toInt(), 0xFF8AC3A8.toInt()),
        CoursePaletteSlot(0xFFD9E9F7.toInt(), 0xFF2E5272.toInt(), 0xFF447199.toInt(), 0xFF263D53.toInt(), 0xFFDDEBF8.toInt(), 0xFF89B4DA.toInt()),
        CoursePaletteSlot(0xFFD9E3EF.toInt(), 0xFF3E526E.toInt(), 0xFF597193.toInt(), 0xFF303B4D.toInt(), 0xFFDDE6F1.toInt(), 0xFF98AECA.toInt()),
        CoursePaletteSlot(0xFFCCE4DF.toInt(), 0xFF2B5C4C.toInt(), 0xFF407F6B.toInt(), 0xFF204238.toInt(), 0xFFD1E7E2.toInt(), 0xFF80BFB0.toInt()),
        CoursePaletteSlot(0xFFE1EDDF.toInt(), 0xFF455D39.toInt(), 0xFF607E51.toInt(), 0xFF35432F.toInt(), 0xFFE4EFE2.toInt(), 0xFF9EC08D.toInt()),
        CoursePaletteSlot(0xFFCFE3F3.toInt(), 0xFF285473.toInt(), 0xFF3E749A.toInt(), 0xFF1E3A50.toInt(), 0xFFD4E6F4.toInt(), 0xFF81B4D9.toInt()),
        CoursePaletteSlot(0xFFD1E9ED.toInt(), 0xFF2B5A61.toInt(), 0xFF407C85.toInt(), 0xFF1D4247.toInt(), 0xFFD6ECEF.toInt(), 0xFF82BCC4.toInt()),
    )

    val sunset = listOf(
        CoursePaletteSlot(0xFFF8D9C6.toInt(), 0xFF81451F.toInt(), 0xFFAD6233.toInt(), 0xFF45291B.toInt(), 0xFFF9DDCC.toInt(), 0xFFE69D72.toInt()),
        CoursePaletteSlot(0xFFF3D0D6.toInt(), 0xFF853F53.toInt(), 0xFFB05870.toInt(), 0xFF462731.toInt(), 0xFFF4D5DA.toInt(), 0xFFE597AB.toInt()),
        CoursePaletteSlot(0xFFF6E1BB.toInt(), 0xFF74531A.toInt(), 0xFF9F742A.toInt(), 0xFF402F19.toInt(), 0xFFF7E4C2.toInt(), 0xFFD9B26E.toInt()),
        CoursePaletteSlot(0xFFECD3DE.toInt(), 0xFF74465E.toInt(), 0xFF9E6281.toInt(), 0xFF402935.toInt(), 0xFFEED7E1.toInt(), 0xFFD59CB9.toInt()),
        CoursePaletteSlot(0xFFF7CEBE.toInt(), 0xFF88432B.toInt(), 0xFFB55F41.toInt(), 0xFF482820.toInt(), 0xFFF8D3C5.toInt(), 0xFFE8987B.toInt()),
        CoursePaletteSlot(0xFFE9D3CC.toInt(), 0xFF70503D.toInt(), 0xFF9A7058.toInt(), 0xFF3E2E27.toInt(), 0xFFEBD7D1.toInt(), 0xFFD0A892.toInt()),
        CoursePaletteSlot(0xFFF4D9CD.toInt(), 0xFF805035.toInt(), 0xFFAC704E.toInt(), 0xFF452E24.toInt(), 0xFFF5DDD2.toInt(), 0xFFE2A686.toInt()),
        CoursePaletteSlot(0xFFF5DCBD.toInt(), 0xFF7D541C.toInt(), 0xFFA8742D.toInt(), 0xFF43301A.toInt(), 0xFFF6E0C4.toInt(), 0xFFDEB274.toInt()),
        CoursePaletteSlot(0xFFEDCCD4.toInt(), 0xFF804259.toInt(), 0xFFAB5D7A.toInt(), 0xFF442833.toInt(), 0xFFEFD1D8.toInt(), 0xFFE097B2.toInt()),
        CoursePaletteSlot(0xFFEDDCC9.toInt(), 0xFF71523A.toInt(), 0xFF9B7354.toInt(), 0xFF3E2F26.toInt(), 0xFFEFE0CF.toInt(), 0xFFD2AB8D.toInt()),
        CoursePaletteSlot(0xFFF6D6BE.toInt(), 0xFF864A25.toInt(), 0xFFB36839.toInt(), 0xFF472B1E.toInt(), 0xFFF7DAC5.toInt(), 0xFFE8A277.toInt()),
        CoursePaletteSlot(0xFFEBD4E4.toInt(), 0xFF704464.toInt(), 0xFF9A608B.toInt(), 0xFF3E2938.toInt(), 0xFFEDD8E7.toInt(), 0xFFD299C3.toInt()),
    )

    fun slots(paletteId: String): List<CoursePaletteSlot> = when (paletteId) {
        "ocean" -> ocean
        "sunset" -> sunset
        else -> classic
    }

    fun colorIndex(name: String): Int = (name.hashCode() and Int.MAX_VALUE) % 12

    fun slotFor(paletteId: String, courseName: String): CoursePaletteSlot =
        slots(paletteId)[colorIndex(courseName)]
}
