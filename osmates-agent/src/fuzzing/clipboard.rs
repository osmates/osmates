// What a desktop's programs offer on the clipboard, as the Linux session helper reads it (ADR-0290).

use crate::clipboard_limits::{MAX_PIXELS, fits};
use crate::selection::files::{self, MAX_LISTED};
use crate::selection::picture::{self, Picture};

// The first byte picks the list. Each entry is an absolute path without a NUL, and what the helper writes for the paths
// reads back as them.
pub fn lists(data: &[u8]) {
    let Some((&kind, list)) = data.split_first() else {
        return;
    };
    let read = if kind % 2 == 0 {
        files::of_uri_list(list)
    } else {
        files::of_copied_files(list)
    };
    let Some(paths) = read else {
        return;
    };
    assert!(
        (1..=MAX_LISTED).contains(&paths.len()),
        "a list of files names 1 to MAX_LISTED"
    );
    assert!(
        paths
            .iter()
            .all(|path| path.starts_with(b"/") && !path.contains(&0)),
        "each path is absolute and without a NUL"
    );
    let written: Vec<&[u8]> = paths.iter().map(Vec::as_slice).collect();
    assert_eq!(
        files::of_uri_list(&files::uri_list(&written)).as_ref(),
        Some(&paths),
        "a list written reads back"
    );
    assert_eq!(
        files::of_copied_files(&files::copied_files(&written)).as_ref(),
        Some(&paths),
        "a list written reads back"
    );
}

pub fn png(data: &[u8]) {
    match picture::decode(data) {
        None => {}
        Some(Picture::TooLarge { width, height }) => {
            assert!(!fits(width, height), "only a size past the limits is left");
        }
        Some(Picture::Pixels {
            width,
            height,
            bgra,
        }) => {
            assert!(
                fits(width, height)
                    && bgra.len() as u64 == u64::from(width) * u64::from(height) * 4
                    && bgra.len() as u64 <= MAX_PIXELS,
                "the pixels are width x height x 4 bytes within MAX_PIXELS"
            );
            assert!(
                bgra.as_chunks::<4>()
                    .0
                    .iter()
                    .all(|pixel| pixel[..3].iter().all(|color| color <= &pixel[3])),
                "the pixels are premultiplied"
            );
            if bgra.len() <= 1 << 20 {
                let again = picture::encode(width, height, &bgra).expect("pixels are written");
                assert_eq!(
                    picture::decode(&again),
                    Some(Picture::Pixels {
                        width,
                        height,
                        bgra
                    }),
                    "a PNG written reads back"
                );
            }
        }
    }
}

pub fn seeds() -> Vec<(&'static str, String, Vec<u8>)> {
    let list = |kind: u8, text: &[u8]| [&[kind], text].concat();
    let paths: [&[u8]; 2] = ["/home/me/Ghi chú.txt".as_bytes(), b"/tmp/a%b"];
    let pixels = [0, 0, 255, 255, 0, 64, 0, 128, 255, 0, 0, 255, 0, 0, 0, 0];
    let png = picture::encode(2, 2, &pixels).expect("pixels are written");
    let mut wide = png.clone();
    wide[16..20].copy_from_slice(&20_000u32.to_be_bytes());
    [
        (
            "agent_clipboard_files",
            "uris",
            list(0, &files::uri_list(&paths)),
        ),
        (
            "agent_clipboard_files",
            "comment-and-localhost",
            list(0, b"# two\r\nfile://localhost/a\r\nFILE:/b/\r\n"),
        ),
        (
            "agent_clipboard_files",
            "web",
            list(0, b"file:///a\r\nhttps://example.com/\r\n"),
        ),
        (
            "agent_clipboard_files",
            "copied",
            list(1, &files::copied_files(&paths)),
        ),
        (
            "agent_clipboard_files",
            "cut",
            list(1, b"cut\nfile:///%FF\0"),
        ),
        ("agent_clipboard_png", "cut", png[..png.len() / 2].to_vec()),
        ("agent_clipboard_png", "rgba", png),
        ("agent_clipboard_png", "too-wide", wide),
    ]
    .map(|(target, label, bytes)| (target, label.to_string(), bytes))
    .to_vec()
}
