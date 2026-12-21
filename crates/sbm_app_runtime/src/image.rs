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
        || stripped
            .split('/')
            .any(|seg| seg.is_empty() || seg == "." || seg == ".." || seg.starts_with('.'))
    {
        return Err(format!("unsafe asset path `{raw}`"));
    }
    if image_mime_for_path(stripped).is_none() {
        return Err(format!("unsupported image extension in `{stripped}`"));
    }
    Ok(stripped.to_string())
}

/// Validates image bytes against expected MIME magic headers and SVG safety rules.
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
        "image/png" => {
            const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";
            if !bytes.starts_with(PNG_MAGIC) {
                return Err("invalid PNG header".into());
            }
        }
        "image/webp" => {
            if bytes.len() < 12 || !bytes.starts_with(b"RIFF") || &bytes[8..12] != b"WEBP" {
                return Err("invalid WebP header".into());
            }
        }
        "image/jpeg" => {
            if bytes.len() < 3 || !bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
                return Err("invalid JPEG header".into());
            }
        }
        "image/gif" => {
            if !(bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a")) {
                return Err("invalid GIF header".into());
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
    for node in doc.descendants() {
        match node.node_type() {
            roxmltree::NodeType::PI => {
                return Err("SVG processing instructions are not allowed".into());
            }
            roxmltree::NodeType::Element => {
                let tag = node.tag_name().name().to_ascii_lowercase();
                if !ALLOWED_SVG_TAGS.contains(&tag.as_str()) {
                    return Err(format!("SVG contains disallowed element `<{tag}>`"));
                }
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
                        validate_css_urls_fragment_only(val)?;
                    } else if val.contains('\\') && compact.contains('(') {
                        return Err("SVG attribute contains escaped CSS function".into());
                    } else if compact.contains("url(") {
                        validate_css_urls_fragment_only(val)?;
                    }
                }
            }
            _ => {}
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

    const TINY_PNG: &[u8] = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";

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
    }

    #[test]
    fn svg_sanitizer_allows_static_and_blocks_active_or_external() {
        let safe = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><linearGradient id="g"/></defs><rect fill="url(#g)" width="24" height="24"/><use href="#g"/></svg>"##;
        assert!(validate_svg_safe(safe).is_ok());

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
