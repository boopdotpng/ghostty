//! LaTeX layout behind a small C ABI.
//!
//! This only does layout: it returns glyphs, rules and paths positioned in em
//! units, and Ghostty rasterizes them with its own font stack and atlas. The
//! Zig side of this ABI is `src/font/math.zig`; keep the two in sync.

use ratex_font::FontId;
use ratex_layout::{layout, to_display_list, validate_layout, LayoutOptions};
use ratex_types::color::Color;
use ratex_types::display_item::{DisplayItem, DisplayList};
use ratex_types::math_style::MathStyle;
use ratex_types::path_command::PathCommand;
use std::panic::catch_unwind;

/// Longest accepted source. RaTeX itself bounds recursion and output size.
const MAX_SOURCE: usize = 4096;
/// Most drawing commands in one formula.
const MAX_ITEMS: usize = 16 * 1024;

/// `Item::font` for text KaTeX has no font for (CJK, emoji).
const FONT_FALLBACK: u32 = u32::MAX;

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    Glyph = 0,
    Line = 1,
    DashedLine = 2,
    Rect = 3,
    Fill = 4,
    Stroke = 5,
}

/// One drawing command. Positions and sizes are in em, with y pointing down
/// from the top of the formula.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Item {
    pub kind: Kind,
    /// Glyph: index into the fonts, or `FONT_FALLBACK`.
    pub font: u32,
    /// Glyph: the codepoint.
    pub codepoint: u32,
    /// 0xRRGGBBAA, or 0 for the surrounding text color.
    pub rgba: u32,
    /// Glyph: the origin on the baseline. Line: the left end of its center.
    /// Otherwise: the top left.
    pub x: f32,
    pub y: f32,
    /// Line: length and thickness. Rect: size. Glyph: `w` is its font scale.
    pub w: f32,
    pub h: f32,
    /// Fill and stroke: the range of path commands.
    pub path_start: u32,
    pub path_len: u32,
}

/// verb: 0 move, 1 line, 2 quad, 3 cubic, 4 close.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Path {
    pub verb: u32,
    pub p: [f32; 6],
}

#[repr(C)]
pub struct Layout {
    pub width: f32,
    /// Above and below the baseline.
    pub height: f32,
    pub depth: f32,
    pub items: *const Item,
    pub items_len: usize,
    pub paths: *const Path,
    pub paths_len: usize,
}

/// `repr(C)` so a pointer to it is also a pointer to its `view`.
#[repr(C)]
struct Owned {
    view: Layout,
    _items: Vec<Item>,
    _paths: Vec<Path>,
}

/// The fonts items refer to by index.
const FONTS: &[(FontId, &str)] = &[
    (FontId::AmsRegular, "KaTeX_AMS-Regular.ttf"),
    (FontId::CaligraphicRegular, "KaTeX_Caligraphic-Regular.ttf"),
    (FontId::FrakturRegular, "KaTeX_Fraktur-Regular.ttf"),
    (FontId::FrakturBold, "KaTeX_Fraktur-Bold.ttf"),
    (FontId::MainBold, "KaTeX_Main-Bold.ttf"),
    (FontId::MainBoldItalic, "KaTeX_Main-BoldItalic.ttf"),
    (FontId::MainItalic, "KaTeX_Main-Italic.ttf"),
    (FontId::MainRegular, "KaTeX_Main-Regular.ttf"),
    (FontId::MathBoldItalic, "KaTeX_Math-BoldItalic.ttf"),
    (FontId::MathItalic, "KaTeX_Math-Italic.ttf"),
    (FontId::SansSerifBold, "KaTeX_SansSerif-Bold.ttf"),
    (FontId::SansSerifItalic, "KaTeX_SansSerif-Italic.ttf"),
    (FontId::SansSerifRegular, "KaTeX_SansSerif-Regular.ttf"),
    (FontId::ScriptRegular, "KaTeX_Script-Regular.ttf"),
    (FontId::Size1Regular, "KaTeX_Size1-Regular.ttf"),
    (FontId::Size2Regular, "KaTeX_Size2-Regular.ttf"),
    (FontId::Size3Regular, "KaTeX_Size3-Regular.ttf"),
    (FontId::Size4Regular, "KaTeX_Size4-Regular.ttf"),
    (FontId::TypewriterRegular, "KaTeX_Typewriter-Regular.ttf"),
];

/// Marks items that take the text color. Fully transparent, so it can't
/// collide with a color a formula asks for.
const TEXT_COLOR: Color = Color::new(0.0, 0.0, 0.0, 0.0);

fn rgba(c: &Color) -> u32 {
    if c.a <= 0.0 {
        return 0;
    }
    let byte = |v: f32| (v.clamp(0.0, 1.0) * 255.0).round() as u32;
    byte(c.r) << 24 | byte(c.g) << 16 | byte(c.b) << 8 | byte(c.a).max(1)
}

fn display_list(src: &str, display: bool) -> Option<DisplayList> {
    let ast = ratex_parser::parser::parse(src).ok()?;
    let style = if display { MathStyle::Display } else { MathStyle::Text };
    let options = LayoutOptions::default().with_style(style).with_color(TEXT_COLOR);
    let root = layout(&ast, &options);
    validate_layout(&root).ok()?;
    let list = to_display_list(&root);
    let sane = |v: f64| v.is_finite() && (0.0..1000.0).contains(&v);
    (list.items.len() <= MAX_ITEMS
        && sane(list.width)
        && sane(list.height.max(0.0))
        && sane(list.depth.max(0.0)))
    .then_some(list)
}

fn build(src: &str, display: bool) -> Option<Owned> {
    let list = display_list(src, display)?;
    let mut items = Vec::with_capacity(list.items.len());
    let mut paths = Vec::new();
    for item in &list.items {
        let mut out = Item {
            kind: Kind::Glyph,
            font: 0,
            codepoint: 0,
            rgba: 0,
            x: 0.0,
            y: 0.0,
            w: 0.0,
            h: 0.0,
            path_start: 0,
            path_len: 0,
        };
        match item {
            DisplayItem::GlyphPath { x, y, scale, font, char_code, color } => {
                let id = FontId::parse(font);
                out.font = id
                    .and_then(|id| FONTS.iter().position(|(f, _)| *f == id))
                    .map_or(FONT_FALLBACK, |i| i as u32);
                out.codepoint = *char_code;
                out.rgba = rgba(color);
                (out.x, out.y, out.w) = (*x as f32, *y as f32, *scale as f32);
            }
            DisplayItem::Line { x, y, width, thickness, color, dashed } => {
                out.kind = if *dashed { Kind::DashedLine } else { Kind::Line };
                out.rgba = rgba(color);
                (out.x, out.y) = (*x as f32, *y as f32);
                (out.w, out.h) = (*width as f32, *thickness as f32);
            }
            DisplayItem::Rect { x, y, width, height, color } => {
                out.kind = Kind::Rect;
                out.rgba = rgba(color);
                (out.x, out.y) = (*x as f32, *y as f32);
                (out.w, out.h) = (*width as f32, *height as f32);
            }
            DisplayItem::Path { x, y, commands, fill, color } => {
                out.kind = if *fill { Kind::Fill } else { Kind::Stroke };
                out.rgba = rgba(color);
                (out.x, out.y) = (*x as f32, *y as f32);
                out.path_start = paths.len() as u32;
                paths.extend(commands.iter().map(path));
                out.path_len = paths.len() as u32 - out.path_start;
            }
        }
        items.push(out);
    }
    let view = Layout {
        width: list.width as f32,
        height: list.height as f32,
        depth: list.depth as f32,
        items: items.as_ptr(),
        items_len: items.len(),
        paths: paths.as_ptr(),
        paths_len: paths.len(),
    };
    Some(Owned { view, _items: items, _paths: paths })
}

fn path(c: &PathCommand) -> Path {
    let (verb, p) = match *c {
        PathCommand::MoveTo { x, y } => (0, [x, y, 0.0, 0.0, 0.0, 0.0]),
        PathCommand::LineTo { x, y } => (1, [x, y, 0.0, 0.0, 0.0, 0.0]),
        PathCommand::QuadTo { x1, y1, x, y } => (2, [x1, y1, x, y, 0.0, 0.0]),
        PathCommand::CubicTo { x1, y1, x2, y2, x, y } => (3, [x1, y1, x2, y2, x, y]),
        PathCommand::Close => (4, [0.0; 6]),
    };
    Path { verb, p: p.map(|v| v as f32) }
}

/// Lay out `src`. Returns null when it isn't valid LaTeX math. The result
/// belongs to the caller, who frees it with `ghostty_math_free`.
///
/// # Safety
/// `src` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ghostty_math_layout(
    src: *const u8,
    len: usize,
    display: bool,
) -> *mut Layout {
    if src.is_null() {
        return std::ptr::null_mut();
    }
    let bytes = std::slice::from_raw_parts(src, len);
    let Ok(text) = std::str::from_utf8(bytes) else {
        return std::ptr::null_mut();
    };
    match layout_guarded(text, display) {
        Some(owned) => Box::into_raw(Box::new(owned)).cast(),
        None => std::ptr::null_mut(),
    }
}

/// Never unwinds into the caller.
fn layout_guarded(text: &str, display: bool) -> Option<Owned> {
    if text.len() > MAX_SOURCE {
        return None;
    }
    catch_unwind(|| build(text, display)).ok().flatten()
}

/// # Safety
/// `layout` must come from `ghostty_math_layout` and not be used again.
#[no_mangle]
pub unsafe extern "C" fn ghostty_math_free(layout: *mut Layout) {
    if !layout.is_null() {
        drop(Box::from_raw(layout.cast::<Owned>()));
    }
}

/// The TrueType data of font `index`, or null past the last font. The data
/// is static.
///
/// # Safety
/// `len` must be writable.
#[no_mangle]
pub unsafe extern "C" fn ghostty_math_font(index: u32, len: *mut usize) -> *const u8 {
    let data = FONTS
        .get(index as usize)
        .and_then(|(_, name)| ratex_katex_fonts::ttf_bytes(name));
    match data {
        Some(data) => {
            let data: &'static [u8] = match data {
                std::borrow::Cow::Borrowed(b) => b,
                std::borrow::Cow::Owned(_) => return std::ptr::null(),
            };
            *len = data.len();
            data.as_ptr()
        }
        None => std::ptr::null(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lays_out_glyphs_rules_and_paths() {
        let l = layout_guarded(r"\frac{a}{\sqrt{b}}", true).unwrap();
        let kinds: Vec<_> = l._items.iter().map(|i| i.kind).collect();
        assert!(kinds.contains(&Kind::Glyph) && kinds.contains(&Kind::Line));
        assert!(l.view.width > 0.0 && l.view.height > 0.0 && l.view.depth > 0.0);
        assert!(l._items.iter().all(|i| i.rgba == 0));
        assert!(l._items.iter().filter(|i| i.kind == Kind::Glyph).all(|i| i.font != FONT_FALLBACK));
    }

    #[test]
    fn explicit_colors_survive() {
        let l = layout_guarded(r"a \color{red} b", true).unwrap();
        let colors: Vec<_> = l._items.iter().map(|i| i.rgba).collect();
        assert_eq!(colors, [0, 0xff0000ff]);
    }

    #[test]
    fn bad_input_is_rejected() {
        assert!(layout_guarded(r"\frac{a}{", true).is_none());
        assert!(layout_guarded(r"\nosuchmacro", true).is_none());
        assert!(layout_guarded(&"{".repeat(5000), true).is_none());
        assert!(layout_guarded(&"x".repeat(MAX_SOURCE + 1), true).is_none());
    }

    #[test]
    fn hostile_nesting_returns() {
        for unit in [r"\sqrt", "x^", r"\left(", r"\hat", r"\frac1"] {
            let n = MAX_SOURCE / unit.len() - 1;
            let _ = layout_guarded(&(unit.repeat(n) + "x"), true);
        }
        let braces = r"\sqrt{".repeat(32) + "x" + &"}".repeat(32);
        assert!(layout_guarded(&braces, true).is_some());
        let _ = layout_guarded(r"\def\a{\a\a}\a", true);
    }

    #[test]
    fn every_font_is_available() {
        for i in 0..FONTS.len() as u32 {
            let mut len = 0;
            assert!(!unsafe { ghostty_math_font(i, &mut len) }.is_null());
            assert!(len > 1000);
        }
        let mut len = 0;
        assert!(unsafe { ghostty_math_font(FONTS.len() as u32, &mut len) }.is_null());
    }

    #[test]
    fn c_abi_round_trip() {
        let src = "x^2";
        unsafe {
            let l = ghostty_math_layout(src.as_ptr(), src.len(), false);
            assert!(!l.is_null());
            assert_eq!((*l).items_len, 2);
            assert_eq!((*(*l).items).codepoint, 'x' as u32);
            ghostty_math_free(l);
            assert!(ghostty_math_layout(b"{".as_ptr(), 1, false).is_null());
        }
    }
}
