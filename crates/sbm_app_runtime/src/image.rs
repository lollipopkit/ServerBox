//! Shared image asset validation, magic-byte sniffing, SVG safety checks, and
//! declarative UI image URI parsing for ServerBox App and Monitor runtimes.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STD;

/// Maximum byte size of a packaged plugin icon (`manifest.icon`).
pub const MAX_PLUGIN_ICON_BYTES: usize = 128 * 1024;
/// Maximum byte size of a packaged plugin image asset (`asset://...`).
pub const MAX_PLUGIN_ASSET_BYTES: usize = 512 * 1024;
/// Maximum encoded length of an inline `data:image/...;base64,...` URI in UI JSON.
pub const MAX_UI_DATA_URI_BYTES: usize = 192 * 1024;
/// Maximum length of a remote `https://` image URL in UI JSON.
pub const MAX_UI_URL_BYTES: usize = 2048;
/// Maximum explicit width/height dimension (logical pixels) for `UiNode::Image`.
pub const MAX_IMAGE_DIM: f32 = 2048.0;
/// Maximum border radius (logical pixels) for `UiNode::Image`.
pub const MAX_IMAGE_RADIUS: f32 = 256.0;
/// Maximum intrinsic width or height (pixels) for decoded raster plugin images.
pub const MAX_RASTER_DIMENSION: u32 = 4096;
/// Maximum total decoded pixel count (`width * height`) for raster plugin images
/// (4 MP = 16 MiB RGBA max), defending against compressed decompression bombs.
pub const MAX_RASTER_PIXELS: u64 = 4 * 1024 * 1024;
/// Maximum nested subdirectory depth below `assets/` for packaged image assets.
pub const MAX_ASSET_SUBDIR_DEPTH: usize = 8;
const MAX_ASSET_PATH_BYTES: usize = 200;

/// Parsed and validated source of a declarative `UiNode::Image` or
/// `ListTile.leadingImage`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiImageSourceKind {
    /// Packaged asset relative path (already normalized, e.g. `assets/banner.png`).
    Asset(String),
    /// Bounded inline base64 data URI with validated image bytes.
    DataUri { mime: &'static str },
    /// Remote `https://` URL (must be gated on `network` permission).
    RemoteHttps,
}

/// Maps an allowed image file extension (lowercased) to its canonical MIME type.
pub fn image_mime_for_path(path: &str) -> Option<&'static str> {
    let lower = path.to_ascii_lowercase();
    if lower.ends_with(".png") {
        Some("image/png")
    } else if lower.ends_with(".webp") {
        Some("image/webp")
    } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        Some("image/jpeg")
    } else if lower.ends_with(".gif") {
        Some("image/gif")
    } else if lower.ends_with(".svg") {
        Some("image/svg+xml")
    } else {
        None
    }
}

/// Normalizes and validates a packaged relative image asset path
/// (e.g. `assets/icon.png`), rejecting traversal, hidden segments, symlinks
/// markers, control characters, and unsupported file extensions.
pub fn validate_asset_rel_path(raw: &str) -> Result<String, String> {
    let stripped = raw.strip_prefix("./").unwrap_or(raw);
    if stripped.is_empty()
        || stripped.len() > MAX_ASSET_PATH_BYTES
        || !stripped.starts_with("assets/")
        || stripped.starts_with('/')
        || stripped.contains('\\')
        || !stripped
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'/'))
    {
        return Err(format!("unsafe asset path `{raw}`"));
    }
    let mut seg_count = 0usize;
    for seg in stripped.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || seg.starts_with('.') {
            return Err(format!("unsafe asset path `{raw}`"));
        }
        seg_count += 1;
    }
    // `assets/<file>` has 2 segments (depth 0); allow up to MAX_ASSET_SUBDIR_DEPTH nested dirs.
    if seg_count > MAX_ASSET_SUBDIR_DEPTH + 2 {
        return Err(format!("asset path exceeds maximum nesting depth `{raw}`"));
    }
    if image_mime_for_path(stripped).is_none() {
        return Err(format!("unsupported image extension in `{stripped}`"));
    }
    Ok(stripped.to_string())
}

/// Parses intrinsic `(width, height)` pixel dimensions directly from PNG, GIF,
/// WebP, or JPEG headers without allocating a full decoded framebuffer.
pub fn parse_raster_dimensions(mime: &str, bytes: &[u8]) -> Result<(u32, u32), String> {
    match mime {
        "image/png" => {
            const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";
            if bytes.len() < 24 || !bytes.starts_with(PNG_MAGIC) || &bytes[12..16] != b"IHDR" {
                return Err("invalid or truncated PNG header".into());
            }
            let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
            let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
            Ok((w, h))
        }
        "image/gif" => {
            if bytes.len() < 10 || !(bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a")) {
                return Err("invalid or truncated GIF header".into());
            }
            let w = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
            let h = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
            Ok((w, h))
        }
        "image/webp" => {
            if bytes.len() < 16 || !bytes.starts_with(b"RIFF") || &bytes[8..12] != b"WEBP" {
                return Err("invalid WebP header".into());
            }
            match &bytes[12..16] {
                b"VP8 " => {
                    if bytes.len() < 30 || bytes[23..26] != [0x9D, 0x01, 0x2A] {
                        return Err("invalid VP8 WebP frame header".into());
                    }
                    let w = (u16::from_le_bytes([bytes[26], bytes[27]]) & 0x3FFF) as u32;
                    let h = (u16::from_le_bytes([bytes[28], bytes[29]]) & 0x3FFF) as u32;
                    Ok((w, h))
                }
                b"VP8L" => {
                    if bytes.len() < 25 || bytes[20] != 0x2F {
                        return Err("invalid VP8L WebP header".into());
                    }
                    let bits = u32::from_le_bytes([bytes[21], bytes[22], bytes[23], bytes[24]]);
                    let w = (bits & 0x3FFF) + 1;
                    let h = ((bits >> 14) & 0x3FFF) + 1;
                    Ok((w, h))
                }
                b"VP8X" => {
                    if bytes.len() < 30 {
                        return Err("truncated VP8X WebP header".into());
                    }
                    let w = 1 + (bytes[24] as u32 | ((bytes[25] as u32) << 8) | ((bytes[26] as u32) << 16));
                    let h = 1 + (bytes[27] as u32 | ((bytes[28] as u32) << 8) | ((bytes[29] as u32) << 16));
                    Ok((w, h))
                }
                _ => Err("unsupported WebP chunk type".into()),
            }
        }
        "image/jpeg" => {
            if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 || bytes[2] != 0xFF {
                return Err("invalid JPEG header".into());
            }
            let mut pos = 2usize;
            while pos < bytes.len() {
                if bytes[pos] != 0xFF {
                    return Err("invalid JPEG marker prefix".into());
                }
                while pos < bytes.len() && bytes[pos] == 0xFF {
                    pos += 1;
                }
                if pos >= bytes.len() {
                    break;
                }
                let marker = bytes[pos];
                pos += 1;
                if marker == 0x00 {
                    return Err("unexpected stuffed byte in JPEG header".into());
                }
                if marker == 0xD9 || marker == 0xDA {
                    break;
                }
                if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
                    continue;
                }
                if pos + 2 > bytes.len() {
                    return Err("truncated JPEG marker".into());
                }
                let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
                if seg_len < 2 || pos + seg_len > bytes.len() {
                    return Err("invalid JPEG segment length".into());
                }
                if matches!(
                    marker,
                    0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF
                ) {
                    if seg_len < 7 {
                        return Err("truncated JPEG SOF segment".into());
                    }
                    let h = u16::from_be_bytes([bytes[pos + 3], bytes[pos + 4]]) as u32;
                    let w = u16::from_be_bytes([bytes[pos + 5], bytes[pos + 6]]) as u32;
                    return Ok((w, h));
                }
                pos += seg_len;
            }
            Err("JPEG missing SOF dimensions".into())
        }
        other => Err(format!("unsupported raster MIME `{other}`")),
    }
}

/// Validates image bytes against expected MIME magic headers, intrinsic raster
/// pixel bounds (defending against decompression bombs), and SVG safety rules.
pub fn validate_image_bytes_for_mime(
    mime: &'static str,
    bytes: &[u8],
    max_bytes: usize,
) -> Result<(), String> {
    if bytes.is_empty() {
        return Err("image payload is empty".into());
    }
    if bytes.len() > max_bytes {
        return Err(format!("image exceeds max size {max_bytes} bytes"));
    }
    match mime {
        "image/png" | "image/webp" | "image/jpeg" | "image/gif" => {
            let (w, h) = parse_raster_dimensions(mime, bytes)?;
            if w == 0 || h == 0 {
                return Err("raster image has zero dimension".into());
            }
            if w > MAX_RASTER_DIMENSION
                || h > MAX_RASTER_DIMENSION
                || (w as u64).saturating_mul(h as u64) > MAX_RASTER_PIXELS
            {
                return Err(format!(
                    "raster image dimensions {w}x{h} exceed max bounds ({MAX_RASTER_DIMENSION}px / {MAX_RASTER_PIXELS} pixels)"
                ));
            }
        }
        "image/svg+xml" => {
            validate_svg_safe(bytes)?;
        }
        other => return Err(format!("unsupported image MIME `{other}`")),
    }
    Ok(())
}

/// Validates packaged image bytes by path extension, size cap, and magic bytes.
pub fn validate_packaged_image(
    rel_path: &str,
    bytes: &[u8],
    max_bytes: usize,
) -> Result<&'static str, String> {
    let norm = validate_asset_rel_path(rel_path)?;
    let mime = image_mime_for_path(&norm).ok_or_else(|| format!("unsupported image `{norm}`"))?;
    validate_image_bytes_for_mime(mime, bytes, max_bytes)?;
    Ok(mime)
}

/// Static, self-contained SVG element local-names permitted in plugin images.
/// Explicitly excludes scripting, styles, animations, foreign objects, links,
/// and external image elements (`script`, `style`, `foreignObject`, `animate*`,
/// `set`, `image`, `feImage`, `a`, `iframe`, `object`, `embed`, etc.).
const ALLOWED_SVG_TAGS: &[&str] = &[
    "svg",
    "g",
    "defs",
    "symbol",
    "use",
    "title",
    "desc",
    "metadata",
    "path",
    "rect",
    "circle",
    "ellipse",
    "line",
    "polyline",
    "polygon",
    "text",
    "tspan",
    "textpath",
    "lineargradient",
    "radialgradient",
    "stop",
    "pattern",
    "clippath",
    "mask",
    "marker",
    "filter",
    "feblend",
    "fecolormatrix",
    "fecomponenttransfer",
    "fecomposite",
    "feconvolvematrix",
    "fediffuselighting",
    "fedisplacementmap",
    "fedistantlight",
    "fedropshadow",
    "feflood",
    "fefunca",
    "fefuncb",
    "fefuncg",
    "fefuncr",
    "fegaussianblur",
    "femerge",
    "femergenode",
    "femorphology",
    "feoffset",
    "fepointlight",
    "fespecularlighting",
    "fespotlight",
    "fetile",
    "feturbulence",
];

fn validate_css_urls_fragment_only(value: &str) -> Result<(), String> {
    let lower = value.to_ascii_lowercase();
    let mut search = lower.as_str();
    while let Some(pos) = search.find("url(") {
        let after = &search[pos + 4..];
        let Some(end) = after.find(')') else {
            return Err("SVG contains unterminated CSS url()".into());
        };
        let inner = after[..end].trim();
        let unquoted = inner.trim_matches(|c| c == '"' || c == '\'').trim();
        if !unquoted.starts_with('#') {
            return Err("SVG contains external CSS url() reference".into());
        }
        search = &after[end + 1..];
    }
    Ok(())
}

const MAX_SVG_FILTERS: usize = 16;
const MAX_SVG_FILTER_PRIMITIVES: usize = 32;
const MAX_SVG_FILTER_LAYERS: usize = 64;
const MAX_SVG_FILTER_NESTING: usize = 1;
const BUILTIN_SVG_FILTER_INPUTS: &[&str] = &[
    "SourceGraphic",
    "SourceAlpha",
    "BackgroundImage",
    "BackgroundAlpha",
    "FillPaint",
    "StrokePaint",
];

struct FilterAttrs<'a> {
    in1: Option<&'a str>,
    in2: Option<&'a str>,
    result: Option<&'a str>,
}

fn validate_filter_attr_set<'a>(node: roxmltree::Node<'a, 'a>) -> Result<FilterAttrs<'a>, String> {
    let mut in1: Option<&'a str> = None;
    let mut in2: Option<&'a str> = None;
    let mut result: Option<&'a str> = None;
    for attr in node.attributes() {
        let local = attr.name();
        let lower = local.to_ascii_lowercase();
        if !matches!(lower.as_str(), "in" | "in2" | "result") {
            continue;
        }
        // Reject namespaced (e.g. x:in) or non-lowercase (e.g. IN) shadowing attributes.
        if attr.namespace().is_some() || local != lower {
            return Err(format!("SVG filter contains disallowed attribute `{local}`"));
        }
        let raw = attr.value();
        if raw.is_empty() || raw.chars().any(char::is_whitespace) {
            return Err(format!("SVG filter attribute `{local}` must be a non-empty token"));
        }
        let slot = match lower.as_str() {
            "in" => &mut in1,
            "in2" => &mut in2,
            _ => &mut result,
        };
        if slot.is_some() {
            return Err(format!("SVG filter contains duplicate `{local}` attribute"));
        }
        *slot = Some(raw);
    }
    Ok(FilterAttrs { in1, in2, result })
}

fn validate_svg_filter_bounds(filter_node: roxmltree::Node<'_, '_>) -> Result<(), String> {
    use std::collections::{HashMap, HashSet};

    let children: Vec<_> = filter_node.children().filter(|n| n.is_element()).collect();
    if children.len() > MAX_SVG_FILTER_PRIMITIVES {
        return Err("SVG filter exceeds maximum primitive count".into());
    }
    let mut declared_results: HashSet<&str> = HashSet::new();
    let mut parsed_children = Vec::with_capacity(children.len());
    for child in children {
        let tag = child.tag_name().name().to_ascii_lowercase();
        if matches!(tag.as_str(), "title" | "desc" | "metadata") {
            if child.children().any(|n| n.is_element()) {
                return Err("SVG filter metadata element cannot contain child elements".into());
            }
            continue;
        }
        if !tag.starts_with("fe") {
            return Err(format!("SVG filter contains disallowed child `<{tag}>`"));
        }
        let attrs = validate_filter_attr_set(child)?;
        if let Some(r) = attrs.result
            && !declared_results.insert(r)
        {
            return Err("SVG filter contains duplicate result identifier".into());
        }
        parsed_children.push((child, tag, attrs));
    }

    let mut counts: HashMap<&str, usize> = HashMap::new();
    let mut prev_count: usize = 1;
    let mut total_layers: usize = 0;

    let resolve_input = |reference: Option<&str>,
                         prev: usize,
                         counts: &HashMap<&str, usize>|
     -> Result<usize, String> {
        match reference {
            None => Ok(prev),
            Some(r) => {
                if let Some(&c) = counts.get(r) {
                    Ok(c)
                } else if BUILTIN_SVG_FILTER_INPUTS.contains(&r) {
                    Ok(1)
                } else {
                    Err(format!("SVG filter references unknown or forward input `{r}`"))
                }
            }
        }
    };

    for (child, tag, attrs) in parsed_children {
        let sub_elements: Vec<_> = child.children().filter(|n| n.is_element()).collect();
        let layer_count = if tag == "femerge" {
            if sub_elements.len() > MAX_SVG_FILTER_LAYERS {
                return Err("SVG feMerge exceeds layer budget".into());
            }
            if sub_elements.is_empty() {
                1
            } else {
                let mut sum: usize = 0;
                for mnode in sub_elements {
                    if !mnode.tag_name().name().eq_ignore_ascii_case("femergenode") {
                        return Err("SVG feMerge may only contain feMergeNode children".into());
                    }
                    if mnode.children().any(|n| n.is_element()) {
                        return Err("SVG feMergeNode cannot contain child elements".into());
                    }
                    let m_attrs = validate_filter_attr_set(mnode)?;
                    let c = resolve_input(m_attrs.in1, prev_count, &counts)?;
                    sum = sum.saturating_add(c);
                    if sum > MAX_SVG_FILTER_LAYERS {
                        return Err("SVG filter expansion exceeds layer budget".into());
                    }
                }
                sum
            }
        } else {
            // Enforce strict child allowlist per primitive so nested `fe*` cannot hide inside subtrees.
            match tag.as_str() {
                "fecomponenttransfer" => {
                    for sub in sub_elements {
                        let stag = sub.tag_name().name().to_ascii_lowercase();
                        if !matches!(stag.as_str(), "fefuncr" | "fefuncg" | "fefuncb" | "fefunca")
                            || sub.children().any(|n| n.is_element())
                        {
                            return Err("SVG feComponentTransfer contains disallowed child".into());
                        }
                    }
                }
                "fediffuselighting" | "fespecularlighting" => {
                    for sub in sub_elements {
                        let stag = sub.tag_name().name().to_ascii_lowercase();
                        if !matches!(stag.as_str(), "fedistantlight" | "fepointlight" | "fespotlight")
                            || sub.children().any(|n| n.is_element())
                        {
                            return Err("SVG lighting primitive contains disallowed child".into());
                        }
                    }
                }
                _ => {
                    if !sub_elements.is_empty() {
                        return Err(format!("SVG filter primitive `<{tag}>` cannot contain child elements"));
                    }
                }
            }
            let in1 = resolve_input(attrs.in1, prev_count, &counts)?;
            let is_binary = matches!(tag.as_str(), "feblend" | "fecomposite" | "fedisplacementmap");
            let count = if is_binary || attrs.in2.is_some() {
                let in2 = resolve_input(attrs.in2, prev_count, &counts)?;
                in1.saturating_add(in2)
            } else {
                in1
            };
            if count > MAX_SVG_FILTER_LAYERS {
                return Err("SVG filter expansion exceeds layer budget".into());
            }
            count
        };
        total_layers = total_layers.saturating_add(layer_count);
        if total_layers > MAX_SVG_FILTER_LAYERS {
            return Err("SVG filter total expanded layers exceed budget".into());
        }
        prev_count = layer_count;
        if let Some(r) = attrs.result {
            counts.insert(r, layer_count);
        }
    }
    Ok(())
}

/// Parses SVG via a strict XML parser (`roxmltree`, DTD disabled) and enforces
/// a static SVG element allowlist plus decoded attribute validation so
/// namespace-prefixed tags, XML entity tricks, processing instructions, active
/// handlers, SMIL animations, and external fetches are all rejected.
pub fn validate_svg_safe(bytes: &[u8]) -> Result<(), String> {
    if bytes.contains(&0) {
        return Err("SVG contains NUL byte".into());
    }
    let text = std::str::from_utf8(bytes).map_err(|_| "SVG must be valid UTF-8".to_string())?;
    let trimmed = text.trim_start_matches('\u{feff}').trim();
    let opts = roxmltree::ParsingOptions {
        allow_dtd: false,
        nodes_limit: 4096,
        ..roxmltree::ParsingOptions::default()
    };
    let doc = roxmltree::Document::parse_with_options(trimmed, opts)
        .map_err(|e| format!("invalid or disallowed SVG XML: {e}"))?;
    let root = doc.root_element();
    if !root.tag_name().name().eq_ignore_ascii_case("svg") {
        return Err("SVG root element must be <svg>".into());
    }
    let mut filter_count: usize = 0;
    let mut stack: Vec<(roxmltree::Node<'_, '_>, usize, bool)> = vec![(doc.root(), 0, false)];
    while let Some((node, filter_attr_depth, in_filter)) = stack.pop() {
        let mut next_depth = filter_attr_depth;
        let mut next_in_filter = in_filter;
        match node.node_type() {
            roxmltree::NodeType::PI => {
                return Err("SVG processing instructions are not allowed".into());
            }
            roxmltree::NodeType::Element => {
                let tag = node.tag_name().name().to_ascii_lowercase();
                if !ALLOWED_SVG_TAGS.contains(&tag.as_str()) {
                    return Err(format!("SVG contains disallowed element `<{tag}>`"));
                }
                if tag == "filter" {
                    if in_filter {
                        return Err("SVG nested filter elements are not allowed".into());
                    }
                    filter_count += 1;
                    if filter_count > MAX_SVG_FILTERS {
                        return Err("SVG exceeds maximum filter count".into());
                    }
                    validate_svg_filter_bounds(node)?;
                    next_in_filter = true;
                } else if tag.starts_with("fe") && !in_filter {
                    return Err(format!("SVG filter primitive `<{tag}>` must appear inside <filter>"));
                }
                let mut applies_filter = false;
                for attr in node.attributes() {
                    let name = attr.name().to_ascii_lowercase();
                    if name.starts_with("on")
                        || matches!(
                            name.as_str(),
                            "src" | "action" | "formaction" | "data" | "ping"
                        )
                    {
                        return Err(format!("SVG contains disallowed attribute `{name}`"));
                    }
                    let val = attr.value();
                    let compact: String = val
                        .chars()
                        .filter(|c| !c.is_ascii_whitespace() && !c.is_control())
                        .collect::<String>()
                        .to_ascii_lowercase();
                    if compact.contains("javascript:")
                        || compact.contains("vbscript:")
                        || compact.contains("data:")
                    {
                        return Err("SVG attribute contains forbidden URI scheme".into());
                    }
                    if name == "filter" && !compact.is_empty() && compact != "none" {
                        applies_filter = true;
                    }
                    if name == "href" {
                        let t = val.trim();
                        if !t.is_empty() && !t.starts_with('#') {
                            return Err("SVG contains external href reference".into());
                        }
                    }
                    if name == "style" {
                        if val.contains('\\')
                            || compact.contains("@import")
                            || compact.contains("expression(")
                        {
                            return Err("SVG style attribute contains disallowed CSS construct".into());
                        }
                        if compact.contains("filter:") {
                            applies_filter = true;
                        }
                        validate_css_urls_fragment_only(val)?;
                    } else if val.contains('\\') && compact.contains('(') {
                        return Err("SVG attribute contains escaped CSS function".into());
                    } else if compact.contains("url(") {
                        validate_css_urls_fragment_only(val)?;
                    }
                }
                if applies_filter {
                    next_depth += 1;
                    if next_depth > MAX_SVG_FILTER_NESTING {
                        return Err("SVG nested filter application is not allowed".into());
                    }
                }
            }
            _ => {}
        }
        for child in node.children() {
            stack.push((child, next_depth, next_in_filter));
        }
    }
    Ok(())
}

/// Validates and classifies a declarative UI image source URI.
///
/// Allowed schemes:
/// - `asset://<relative-image-path>`
/// - `data:image/(png|webp|jpeg|gif|svg+xml);base64,<payload>`
/// - `https://<host>...` (caller must gate on `network` permission)
pub fn parse_ui_image_src(src: &str) -> Result<UiImageSourceKind, String> {
    if src.is_empty() || src.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err("invalid image source".into());
    }
    if let Some(rel) = src.strip_prefix("asset://") {
        let norm = validate_asset_rel_path(rel)?;
        return Ok(UiImageSourceKind::Asset(norm));
    }
    if let Some(rest) = src.strip_prefix("data:") {
        if src.len() > MAX_UI_DATA_URI_BYTES {
            return Err(format!("inline data URI exceeds max {MAX_UI_DATA_URI_BYTES} bytes"));
        }
        let (header, b64) = rest
            .split_once(',')
            .ok_or_else(|| "malformed data URI".to_string())?;
        let mime: &'static str = match header {
            "image/png;base64" => "image/png",
            "image/webp;base64" => "image/webp",
            "image/jpeg;base64" => "image/jpeg",
            "image/gif;base64" => "image/gif",
            "image/svg+xml;base64" => "image/svg+xml",
            _ => return Err(format!("unsupported data URI media type `{header}`")),
        };
        if b64.is_empty() {
            return Err("empty data URI payload".into());
        }
        let decoded = BASE64_STD
            .decode(b64)
            .map_err(|_| "invalid base64 in image data URI".to_string())?;
        validate_image_bytes_for_mime(mime, &decoded, MAX_UI_DATA_URI_BYTES)?;
        return Ok(UiImageSourceKind::DataUri { mime });
    }
    if src.starts_with("https://") {
        if src.len() > MAX_UI_URL_BYTES {
            return Err(format!("remote image URL exceeds max {MAX_UI_URL_BYTES} bytes"));
        }
        if src.bytes().any(|b| b.is_ascii_whitespace()) {
            return Err("remote image URL must not contain whitespace".into());
        }
        let parsed = url::Url::parse(src).map_err(|_| "invalid remote image URL".to_string())?;
        if parsed.scheme() != "https"
            || parsed.host().is_none()
            || !parsed.username().is_empty()
            || parsed.password().is_some()
        {
            return Err("remote image URL has invalid authority".into());
        }
        return Ok(UiImageSourceKind::RemoteHttps);
    }
    Err("unsupported image URI scheme (expected asset://, data:image/*;base64, or https://)".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    // Valid 1x1 PNG header + IHDR chunk.
    const TINY_PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89,
    ];

    #[test]
    fn validates_asset_paths_and_magic_bytes() {
        assert_eq!(validate_asset_rel_path("assets/icon.png").unwrap(), "assets/icon.png");
        assert_eq!(validate_asset_rel_path("./assets/logo.svg").unwrap(), "assets/logo.svg");
        for bad in ["../a.png", "/etc/passwd.png", "icon.png", "assets/.hidden.png", "assets/a.wasm", "a\\b.png", ""] {
            assert!(validate_asset_rel_path(bad).is_err(), "expected reject for {bad:?}");
        }
        assert_eq!(
            validate_packaged_image("assets/icon.png", TINY_PNG, MAX_PLUGIN_ICON_BYTES).unwrap(),
            "image/png"
        );
        assert!(validate_packaged_image("assets/icon.png", b"not a png", MAX_PLUGIN_ICON_BYTES).is_err());
        assert!(validate_packaged_image("assets/icon.png", TINY_PNG, 4).is_err());

        // Decompression bombs (tiny encoded bytes declaring huge pixel dimensions) must be rejected.
        let mut bomb_png = TINY_PNG.to_vec();
        bomb_png[16..20].copy_from_slice(&12000u32.to_be_bytes());
        bomb_png[20..24].copy_from_slice(&12000u32.to_be_bytes());
        assert!(validate_packaged_image("assets/bomb.png", &bomb_png, MAX_PLUGIN_ICON_BYTES).is_err());

        // 3000x3000 = 9 MP exceeds MAX_RASTER_PIXELS (4 MP) even though each side <= 4096.
        let mut bomb_gif = b"GIF89a\x00\x00\x00\x00".to_vec();
        bomb_gif[6..8].copy_from_slice(&3000u16.to_le_bytes());
        bomb_gif[8..10].copy_from_slice(&3000u16.to_le_bytes());
        assert!(validate_packaged_image("assets/bomb.gif", &bomb_gif, MAX_PLUGIN_ICON_BYTES).is_err());

        // Valid 64x64 GIF passes.
        let mut ok_gif = b"GIF89a\x00\x00\x00\x00".to_vec();
        ok_gif[6..8].copy_from_slice(&64u16.to_le_bytes());
        ok_gif[8..10].copy_from_slice(&64u16.to_le_bytes());
        assert_eq!(
            validate_packaged_image("assets/ok.gif", &ok_gif, MAX_PLUGIN_ICON_BYTES).unwrap(),
            "image/gif"
        );

        // Smuggled JPEG markers without 0xFF prefix or with FF 00 byte-stuffing must be rejected.
        let smuggled_no_ff: &[u8] = &[
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x02,
            0xC0, 0x00, 0x07, 0x08, 0x00, 0x01, 0x00, 0x01,
        ];
        assert!(validate_packaged_image("assets/bad.jpg", smuggled_no_ff, MAX_PLUGIN_ICON_BYTES).is_err());
        let smuggled_ff00: &[u8] = &[
            0xFF, 0xD8, 0xFF, 0x00, 0x00, 0x02,
            0xFF, 0xC0, 0x00, 0x07, 0x08, 0x00, 0x01, 0x00, 0x01,
        ];
        assert!(validate_packaged_image("assets/bad2.jpg", smuggled_ff00, MAX_PLUGIN_ICON_BYTES).is_err());
        let ok_jpg: &[u8] = &[
            0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0x01, 0x11, 0x00, 0xFF, 0xD9,
        ];
        assert_eq!(
            validate_packaged_image("assets/ok.jpg", ok_jpg, MAX_PLUGIN_ICON_BYTES).unwrap(),
            "image/jpeg"
        );
    }

    #[test]
    fn svg_sanitizer_allows_static_and_blocks_active_or_external() {
        let safe = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><linearGradient id="g"/><filter id="f"><feGaussianBlur stdDeviation="2" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs><rect fill="url(#g)" filter="url(#f)" width="24" height="24"/><use href="#g"/></svg>"##;
        assert!(validate_svg_safe(safe).is_ok());

        // Exponential feMerge DAG (2^30 expanded layers) must be rejected before parsing/compiling.
        let mut fe_bomb = String::from(
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="b"><feGaussianBlur result="r0"/>"#,
        );
        for i in 1..=30 {
            fe_bomb.push_str(&format!(
                r#"<feMerge result="r{i}"><feMergeNode in="r{}"/><feMergeNode in="r{}"/></feMerge>"#,
                i - 1,
                i - 1
            ));
        }
        fe_bomb.push_str(r#"</filter></defs><rect filter="url(#b)" width="10" height="10"/></svg>"#);
        assert!(validate_svg_safe(fe_bomb.as_bytes()).is_err());

        // Forward/cyclic filter references, duplicate result names, nested fe* primitives,
        // shadowed/spaced filter attributes, unknown/implicit inputs, unbounded binary chains,
        // and nested filtered elements must all be rejected.
        for bad_filter in [
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feMerge result="a"><feMergeNode in="b"/></feMerge><feGaussianBlur result="b"/></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result="a"/><feGaussianBlur result="a"/></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result="r0"><feMerge result="r1"><feMergeNode in="r0"/></feMerge></feGaussianBlur></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result="r0"/><feMerge><feMergeNode IN="SourceGraphic" in="r0"/></feMerge></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result=" "/><feMerge><feMergeNode in=" "/></feMerge></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/><feMerge><feMergeNode in="implicit_result_0"/></feMerge></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/></filter></defs></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/></filter></defs><g filter="url(#f)"><g filter="url(#f)"><rect width="4" height="4"/></g></g></svg>"#,
        ] {
            assert!(
                validate_svg_safe(bad_filter.as_bytes()).is_err(),
                "expected filter reject for {bad_filter}"
            );
        }

        for bad in [
            br#"<svg><script>alert(1)</script></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:s="http://www.w3.org/2000/svg"><s:script>alert(1)</s:script></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:s="http://www.w3.org/2000/svg"><s:foreignObject><div/></s:foreignObject></svg>"#.as_slice(),
            br#"<?xml-stylesheet type="text/css" href="https://evil.test/x.css"?><svg xmlns="http://www.w3.org/2000/svg"/>"#.as_slice(),
            br#"<!--<svg--><html xmlns="http://www.w3.org/1999/xhtml"><script>alert(1)</script></html>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><style>rect{fill:&#x75;rl(https://evil.test/x)}</style></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><rect style="fill:\75rl(https://evil.test/x)"/></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="\75rl(https://evil.test/x)"/></svg>"#.as_slice(),
            br#"<svg onload="alert(1)"></svg>"#.as_slice(),
            br#"<svg><image href="https://evil.test/x.png"/></svg>"#.as_slice(),
            br#"<svg><image xlink:href="https://evil.test/x.png"/></svg>"#.as_slice(),
            br#"<svg><rect fill="url(https://evil.test/x)"/></svg>"#.as_slice(),
            br#"<!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><svg>&xxe;</svg>"#.as_slice(),
            br#"<svg><foreignObject><body>hi</body></foreignObject></svg>"#.as_slice(),
            br#"<svg><animate attributeName="href" to="javascript:alert(1)"/></svg>"#.as_slice(),
        ] {
            assert!(validate_svg_safe(bad).is_err(), "expected SVG reject for {:?}", std::str::from_utf8(bad));
        }
    }

    #[test]
    fn parses_ui_image_uris() {
        assert_eq!(
            parse_ui_image_src("asset://assets/banner.webp").unwrap(),
            UiImageSourceKind::Asset("assets/banner.webp".into())
        );
        let data_uri = format!("data:image/png;base64,{}", BASE64_STD.encode(TINY_PNG));
        assert_eq!(
            parse_ui_image_src(&data_uri).unwrap(),
            UiImageSourceKind::DataUri { mime: "image/png" }
        );
        assert_eq!(
            parse_ui_image_src("https://cdn.example.com/pic.png?v=1").unwrap(),
            UiImageSourceKind::RemoteHttps
        );
        for bad in [
            "http://example.com/a.png",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "https://user:pass@example.com/a.png",
            "https://example.com:notaport/a.png",
            "asset://../escape.png",
            "data:text/html;base64,PGh0bWw+",
            "data:image/png;base64,bm90YXBuZw==",
        ] {
            assert!(parse_ui_image_src(bad).is_err(), "expected reject for {bad:?}");
        }
    }
}
