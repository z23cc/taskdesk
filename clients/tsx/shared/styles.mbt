// The style table `TaskDeskSlice.tsx` refers to by id. Script only ever names
// a style; both hosts register the same table, so the slice lays out alike.

///|
pub const STYLE_ROW : Int32 = 1

///|
pub const STYLE_ROW_SELECTED : Int32 = 2

///|
pub const STYLE_BANNER : Int32 = 27

///|
/// The detail pane's title, whose text the controller owns: script mounts it
/// with this style and never writes it again.
pub const STYLE_PANE_TITLE : Int32 = 24

///|
fn text_style(size : Float, color : @nb.Color) -> @engine.TextStyle {
  { ..@engine.TextStyle::default(), font_size_pt: size, color, }
}

///|
fn panel(bg : @nb.Color) -> @engine.PaintStyle? {
  Some({ ..@engine.PaintStyle::default(), bg, radius: @nb.Corners::all(6.0), })
}

///|
fn pad(l : @engine.LayoutStyle, p : Float) -> @engine.LayoutStyle {
  { ..l, pad_t: p, pad_r: p, pad_b: p, pad_l: p, }
}

///|
/// Registers the slice's styles on `host`. Unknown ids fall back to the
/// host's default style, so a missing entry degrades the look, not the run.
pub fn register_styles(host : @runtime_abi.RuntimeHost) -> Unit {
  let base = @engine.LayoutStyle::default()
  let ink = @nb.Color::rgb(28, 30, 36)
  let muted = @nb.Color::rgb(96, 102, 116)
  let accent = @nb.Color::rgb(36, 99, 235)
  let column = { ..base, direction: Column, gap: 6.0, }
  let row = { ..base, direction: Row, gap: 10.0, align_items: Center, }
  let entries : Array[(Int32, @runtime_abi.StyleSpec)] = [
    (
      STYLE_ROW,
      {
        layout: pad({ ..row, flex_grow: 1.0, }, 8.0),
        paint: None,
        text: text_style(14.0, ink),
      },
    ),
    (
      STYLE_ROW_SELECTED,
      {
        layout: pad({ ..row, flex_grow: 1.0, }, 8.0),
        paint: panel(@nb.Color::rgb(219, 234, 254)),
        text: text_style(14.0, ink),
      },
    ),
    (
      10,
      {
        layout: { ..base, flex_grow: 1.0, },
        paint: None,
        text: text_style(14.0, ink),
      },
    ),
    (11, { layout: base, paint: None, text: text_style(12.0, muted), }),
    (12, { layout: base, paint: None, text: text_style(12.0, accent), }),
    (
      13,
      {
        layout: base,
        paint: None,
        text: text_style(11.0, @nb.Color::rgb(180, 83, 9)),
      },
    ),
    (
      20,
      {
        layout: pad(
          { ..row, align_items: Start, gap: 16.0, flex_grow: 1.0, },
          12.0,
        ),
        paint: None,
        text: text_style(14.0, ink),
      },
    ),
    (
      21,
      {
        layout: pad({ ..column, flex_grow: 1.0, }, 8.0),
        paint: panel(@nb.Color::rgb(246, 247, 249)),
        text: text_style(14.0, ink),
      },
    ),
    (
      22,
      {
        layout: pad(base, 6.0),
        paint: panel(@nb.Color::rgb(229, 236, 250)),
        text: text_style(13.0, accent),
      },
    ),
    (
      23,
      {
        layout: pad({ ..column, flex_grow: 1.0, }, 8.0),
        paint: panel(@nb.Color::rgb(250, 250, 251)),
        text: text_style(14.0, ink),
      },
    ),
    (
      STYLE_PANE_TITLE,
      { layout: base, paint: None, text: text_style(16.0, ink), },
    ),
    (25, { layout: base, paint: None, text: text_style(11.0, muted), }),
    (
      26,
      {
        layout: base,
        paint: None,
        text: text_style(12.0, @nb.Color::rgb(185, 28, 28)),
      },
    ),
    (
      STYLE_BANNER,
      {
        layout: pad(base, 6.0),
        paint: panel(@nb.Color::rgb(236, 253, 245)),
        text: text_style(12.0, @nb.Color::rgb(4, 120, 87)),
      },
    ),
    (
      28,
      {
        layout: pad(column, 12.0),
        paint: panel(@nb.Color::rgb(239, 244, 255)),
        text: text_style(14.0, ink),
      },
    ),
  ]
  for entry in entries {
    host.register_style(entry.0, entry.1) |> ignore
  }
}
