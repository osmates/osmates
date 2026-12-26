// A desktop's PNG as the 32-bit pixels the agent sends, so that the Mac reads no image file a guest made.

use std::io::Cursor;

use crate::clipboard_limits::{MAX_PIXELS, fits};
use crate::protocol::RpcError;

#[derive(Debug, Clone, PartialEq)]
pub enum Picture {
    // BGRA, top-down and premultiplied.
    Pixels {
        width: u32,
        height: u32,
        bgra: Vec<u8>,
    },
    TooLarge {
        width: u32,
        height: u32,
    },
}

const SIGNATURE: [u8; 16] = [
    0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n', 0, 0, 0, 13, b'I', b'H', b'D', b'R',
];

// From the header alone, which comes first in every PNG.
pub fn size(png: &[u8]) -> Option<(u32, u32)> {
    if !png.starts_with(&SIGNATURE) {
        return None;
    }
    let side = |at: usize| {
        png.get(at..at + 4)
            .map(|bytes| u32::from_be_bytes(bytes.try_into().expect("four bytes")))
            .filter(|&side| side > 0)
    };
    Some((side(16)?, side(20)?))
}

// None for what is no PNG or a damaged one. The size is checked before anything is allocated for it.
pub fn decode(png: &[u8]) -> Option<Picture> {
    let (width, height) = size(png)?;
    if !fits(width, height) {
        return Some(Picture::TooLarge { width, height });
    }
    let mut decoder = png::Decoder::new_with_limits(
        Cursor::new(png),
        png::Limits {
            bytes: MAX_PIXELS as usize,
        },
    );
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    decoder.set_transformations(
        png::Transformations::EXPAND | png::Transformations::ALPHA | png::Transformations::STRIP_16,
    );
    let mut reader = decoder.read_info().ok()?;
    // Grey with alpha or RGBA after the transformations, so never more than four bytes a pixel.
    let mut pixels = vec![
        0;
        reader
            .output_buffer_size()
            .filter(|&size| size as u64 <= MAX_PIXELS)?
    ];
    let frame = reader.next_frame(&mut pixels).ok()?;
    if (frame.width, frame.height) != (width, height) {
        return None;
    }
    pixels.truncate(frame.buffer_size());
    let bgra = match frame.color_type {
        png::ColorType::Rgba => {
            for pixel in pixels.as_chunks_mut::<4>().0 {
                let [red, green, blue, alpha] = [pixel[0], pixel[1], pixel[2], pixel[3]];
                pixel.copy_from_slice(&[
                    premultiplied(blue, alpha),
                    premultiplied(green, alpha),
                    premultiplied(red, alpha),
                    alpha,
                ]);
            }
            pixels
        }
        png::ColorType::GrayscaleAlpha => pixels
            .as_chunks::<2>()
            .0
            .iter()
            .flat_map(|pixel| {
                let grey = premultiplied(pixel[0], pixel[1]);
                [grey, grey, grey, pixel[1]]
            })
            .collect(),
        _ => return None,
    };
    (bgra.len() as u64 == u64::from(width) * u64::from(height) * 4).then_some(Picture::Pixels {
        width,
        height,
        bgra,
    })
}

fn premultiplied(color: u8, alpha: u8) -> u8 {
    ((u32::from(color) * u32::from(alpha) + 127) / 255) as u8
}

pub fn encode(width: u32, height: u32, bgra: &[u8]) -> Result<Vec<u8>, RpcError> {
    let failed = |error: png::EncodingError| {
        RpcError::failed(format!("cannot write the image as a PNG: {error}"))
    };
    let mut rgba = Vec::with_capacity(bgra.len());
    for pixel in bgra.as_chunks::<4>().0 {
        let alpha = u32::from(pixel[3]);
        let color = |byte: u8| {
            (u32::from(byte) * 255 + alpha / 2)
                .checked_div(alpha)
                .map_or(0, |color| color.min(255) as u8)
        };
        rgba.extend([color(pixel[2]), color(pixel[1]), color(pixel[0]), pixel[3]]);
    }
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, width, height);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_compression(png::Compression::Fast);
    encoder.set_source_srgb(png::SrgbRenderingIntent::Perceptual);
    let mut writer = encoder.write_header().map_err(failed)?;
    writer.write_image_data(&rgba).map_err(failed)?;
    writer.finish().map_err(failed)?;
    Ok(png)
}
