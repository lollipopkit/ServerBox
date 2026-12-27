//! Desktop OS clipboard image detection and PNG encoding for terminal paste (#2401).

#[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
const MAX_IMAGE_DIM: usize = 16_384;
#[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
const MAX_RGBA_BYTES: usize = 64 * 1024 * 1024;

#[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
fn encode_rgba_to_png(width: usize, height: usize, rgba: &[u8]) -> Option<Vec<u8>> {
    if width == 0 || height == 0 || width > MAX_IMAGE_DIM || height > MAX_IMAGE_DIM {
        return None;
    }
    let expected = width.checked_mul(height)?.checked_mul(4)?;
    if expected != rgba.len() || rgba.len() > MAX_RGBA_BYTES {
        return None;
    }
    let mut out = Vec::new();
    let mut encoder = png::Encoder::new(&mut out, width as u32, height as u32);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_compression(png::Compression::Fast);
    let mut writer = encoder.write_header().ok()?;
    writer.write_image_data(rgba).ok()?;
    writer.finish().ok()?;
    Some(out)
}

/// Returns true when the desktop OS clipboard currently holds an image.
/// Always returns false on mobile targets or when clipboard access fails.
#[flutter_rust_bridge::frb]
pub fn clipboard_has_image() -> bool {
    #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
    {
        arboard::Clipboard::new()
            .and_then(|mut cb| cb.get_image())
            .is_ok()
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
    {
        false
    }
}

/// Reads an image from the desktop OS clipboard and encodes it as PNG bytes.
/// Returns `None` when no image is present, on mobile targets, or on error.
#[flutter_rust_bridge::frb]
pub fn clipboard_read_image_png() -> Option<Vec<u8>> {
    #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
    {
        let mut cb = arboard::Clipboard::new().ok()?;
        let img = cb.get_image().ok()?;
        encode_rgba_to_png(img.width, img.height, &img.bytes)
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

#[cfg(all(
    test,
    any(target_os = "windows", target_os = "macos", target_os = "linux")
))]
mod tests {
    use super::*;

    #[test]
    fn encodes_valid_rgba_image_to_png() {
        let rgba = [
            255, 0, 0, 255, 0, 255, 0, 255, // row 0
            0, 0, 255, 255, 255, 255, 255, 128, // row 1
        ];
        let encoded = encode_rgba_to_png(2, 2, &rgba).expect("expected valid png");
        assert!(encoded.starts_with(b"\x89PNG\r\n\x1a\n"));

        let decoder = png::Decoder::new(std::io::Cursor::new(&encoded));
        let mut reader = decoder.read_info().expect("decodable png");
        let mut buf = vec![0; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut buf).expect("frame");
        assert_eq!((info.width, info.height), (2, 2));
        assert_eq!(&buf[..info.buffer_size()], &rgba);
    }

    #[test]
    fn rejects_invalid_or_oversized_dimensions() {
        assert!(encode_rgba_to_png(0, 1, &[]).is_none());
        assert!(encode_rgba_to_png(1, 0, &[]).is_none());
        assert!(encode_rgba_to_png(2, 2, &[0; 12]).is_none());
        assert!(encode_rgba_to_png(MAX_IMAGE_DIM + 1, 1, &[0; 4]).is_none());
    }
}
