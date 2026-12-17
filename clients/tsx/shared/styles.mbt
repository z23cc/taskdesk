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
const STYLE_EDIT_PANE = 31

///|
const STYLE_CREATE_PANE = 32

///|
const STYLE_DELETE_CONFIRM = 33

///|
const STYLE_DELETE_ASK = 34

///|
const STYLE_STATUS_LINE = 37

///|
const STYLE_THEME_BUTTON = 38

///|
const STYLE_COPY_BUTTON = 39

///|
const STYLE_DELETE_BUTTON = 42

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
pub fn register_styles(
  host : @runtime_abi.RuntimeHost,
  dark~ : Bool = false,
  filter~ : String = "all",
) -> Unit {
  let base = @engine.LayoutStyle::default()
  let ink = if dark {
    @nb.Color::rgb(228, 232, 240)
  } else {
    @nb.Color::rgb(28, 30, 36)
  }
  let muted = if dark {
    @nb.Color::rgb(170, 180, 200)
  } else {
    @nb.Color::rgb(96, 102, 116)
  }
  let accent = if dark {
    @nb.Color::rgb(152, 190, 255)
  } else {
    @nb.Color::rgb(36, 99, 235)
  }
  let surface = if dark {
    @nb.Color::rgb(24, 28, 36)
  } else {
    @nb.Color::rgb(255, 255, 255)
  }
  let sidebar = if dark {
    @nb.Color::rgb(31, 38, 50)
  } else {
    @nb.Color::rgb(246, 247, 249)
  }
  let detail = if dark {
    @nb.Color::rgb(34, 41, 53)
  } else {
    @nb.Color::rgb(250, 250, 251)
  }
  let button_bg = if dark {
    @nb.Color::rgb(46, 61, 84)
  } else {
    @nb.Color::rgb(229, 236, 250)
  }
  let selected = if dark {
    @nb.Color::rgb(49, 68, 101)
  } else {
    @nb.Color::rgb(219, 234, 254)
  }
  let warning = if dark {
    @nb.Color::rgb(253, 167, 155)
  } else {
    @nb.Color::rgb(185, 28, 28)
  }
  let amber = if dark {
    @nb.Color::rgb(255, 199, 116)
  } else {
    @nb.Color::rgb(180, 83, 9)
  }
  let sse = if dark {
    @nb.Color::rgb(161, 222, 191)
  } else {
    @nb.Color::rgb(4, 120, 87)
  }
  let sse_bg = if dark {
    @nb.Color::rgb(33, 54, 49)
  } else {
    @nb.Color::rgb(236, 253, 245)
  }
  let column = { ..base, direction: Column, gap: 6.0, }
  let row = { ..base, direction: Row, gap: 10.0, align_items: Center, }
  let button : @runtime_abi.StyleSpec = {
    layout: pad(base, 6.0),
    paint: panel(button_bg),
    text: text_style(13.0, accent),
  }
  let pane : @runtime_abi.StyleSpec = {
    layout: column,
    paint: None,
    text: text_style(14.0, ink),
  }
  let entries : Array[(Int32, @runtime_abi.StyleSpec)] = [
    (0, { layout: base, paint: None, text: text_style(14.0, ink), }),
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
        paint: panel(selected),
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
    (13, { layout: base, paint: None, text: text_style(11.0, amber), }),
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
        paint: panel(sidebar),
        text: text_style(14.0, ink),
      },
    ),
    (22, button),
    (
      23,
      {
        layout: pad({ ..column, flex_grow: 1.0, }, 8.0),
        paint: panel(detail),
        text: text_style(14.0, ink),
      },
    ),
    (
      STYLE_PANE_TITLE,
      { layout: base, paint: None, text: text_style(16.0, ink), },
    ),
    (25, { layout: base, paint: None, text: text_style(11.0, muted), }),
    (26, { layout: base, paint: None, text: text_style(12.0, warning), }),
    (
      STYLE_BANNER,
      {
        layout: pad(base, 6.0),
        paint: panel(sse_bg),
        text: text_style(12.0, sse),
      },
    ),
    (
      28,
      {
        layout: pad(column, 12.0),
        paint: panel(button_bg),
        text: text_style(14.0, ink),
      },
    ),
    (29, { layout: pad(row, 8.0), paint: None, text: text_style(14.0, ink), }),
    (
      30,
      {
        layout: { ..column, flex_grow: 1.0, },
        paint: panel(surface),
        text: text_style(14.0, ink),
      },
    ),
    (STYLE_EDIT_PANE, pane),
    (STYLE_CREATE_PANE, pane),
    (
      STYLE_DELETE_CONFIRM,
      { layout: row, paint: None, text: text_style(14.0, ink), },
    ),
    (STYLE_DELETE_ASK, pane),
    (
      36,
      {
        layout: { ..row, gap: 5.0, },
        paint: None,
        text: text_style(14.0, ink),
      },
    ),
    (
      STYLE_STATUS_LINE,
      { layout: pad(base, 8.0), paint: None, text: text_style(12.0, muted), },
    ),
    (STYLE_THEME_BUTTON, button),
    (STYLE_COPY_BUTTON, button),
    (
      40,
      {
        layout: pad(base.with_h(Pt(24.0)), 3.0),
        paint: panel(surface),
        text: text_style(14.0, ink),
      },
    ),
  ]
  entries.push((STYLE_DELETE_BUTTON, button))
  for index, status in ["all", "open", "in_progress", "blocked", "done"] {
    let style = if filter == status {
      { ..button, paint: panel(selected), }
    } else {
      button
    }
    entries.push((45 + index, style))
  }
  host.register_styles(entries) |> ignore
}
