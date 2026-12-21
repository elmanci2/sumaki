# dvui v0.4.0 (parcheado para Sumaki)

Copia de dvui v0.4.0 (commit 85c4cb4c28813743b191c691ba74ccd1cf52eff6) con un único cambio:
glyphs de color para los caracteres que la fuente no tiene (emojis).

- `src/Font.zig`: `Font.color_glyphs` (gancho que pone la app), `GlyphInfo.color`,
  los selectores de variación / ZWJ / tonos de piel no ocupan espacio, y el atlas pinta
  los glyphs de color con el gancho.
- `src/render.zig`: los glyphs de color no se tiñen con el color del texto.

Busca "SUMAKI" para ver cada cambio. La app los dibuja con Apple Color Emoji en
`src/platform/emoji.zig`.
