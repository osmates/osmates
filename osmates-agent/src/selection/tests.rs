use std::sync::Mutex;
use std::time::Duration;

use super::*;

fn soon() -> Instant {
    Instant::now() + Duration::from_secs(5)
}

// A copy another program made, by its types.
#[derive(Default)]
struct Fake {
    types: Vec<(&'static str, Vec<u8>)>,
    changes: Mutex<Vec<u64>>,
    asked: Mutex<Vec<String>>,
}

impl Selection for Fake {
    fn changes(&self) -> Result<u64, RpcError> {
        Ok(self.changes.lock().unwrap().pop().unwrap_or(0))
    }

    fn owns(&self) -> bool {
        false
    }

    fn types(&self, _: Instant) -> Result<Option<Vec<String>>, RpcError> {
        Ok(Some(
            self.types
                .iter()
                .map(|(kind, _)| kind.to_string())
                .collect(),
        ))
    }

    fn receive(&self, kind: &str, limit: usize, _: Instant) -> Result<Option<Received>, RpcError> {
        self.asked.lock().unwrap().push(kind.to_string());
        Ok(self
            .types
            .iter()
            .find(|(offered, _)| *offered == kind)
            .map(|(_, bytes)| {
                if bytes.len() > limit {
                    Received::TooLarge(bytes.len() as u64, bytes[..4096].to_vec())
                } else {
                    Received::Bytes(bytes.clone())
                }
            }))
    }

    fn offer(&self, _: Option<Offer>) -> Result<u64, RpcError> {
        Ok(0)
    }
}

fn copy(types: &[(&'static str, &[u8])]) -> Fake {
    Fake {
        types: types
            .iter()
            .map(|(kind, bytes)| (*kind, bytes.to_vec()))
            .collect(),
        ..Fake::default()
    }
}

fn given(mark: Option<Mark>) -> Given<'static> {
    Given {
        mark,
        concealed: false,
        text: None,
        png: None,
        pixels: None,
        files: None,
    }
}

const BGRA: [u8; 16] = [0, 0, 255, 255, 0, 128, 0, 128, 255, 0, 0, 255, 0, 0, 0, 0];

#[test]
fn files_cross_without_the_text_and_picture_that_describe_them() {
    let fake = copy(&[
        ("text/plain", b"/home/me/a"),
        (PNG, b"an icon"),
        (URI_LIST, b"file:///home/me/a\r\n"),
    ]);
    let copied = read(&fake, soon()).unwrap();
    assert_eq!(copied.files, Some(vec![b"/home/me/a".to_vec()]));
    assert_eq!((copied.text, copied.picture), (None, None));
    assert_eq!(*fake.asked.lock().unwrap(), [URI_LIST]);
}

#[test]
fn a_list_of_web_addresses_is_text() {
    let copied = read(
        &copy(&[
            (URI_LIST, b"https://example.com/\r\n"),
            ("text/plain;charset=utf-8", "Xin chào".as_bytes()),
            ("text/plain", b"Xin ch?o"),
        ]),
        soon(),
    )
    .unwrap();
    assert_eq!(copied.files, None);
    assert_eq!(
        copied.text,
        Some(Text::Bytes("Xin chào".as_bytes().to_vec()))
    );
    assert_eq!((copied.mark, copied.concealed), (None, false));
}

#[test]
fn text_that_is_not_utf8_and_types_that_do_not_cross_are_left() {
    let copied = read(
        &copy(&[("text/plain", &[0xFF]), ("text/html", b"<b>")]),
        soon(),
    )
    .unwrap();
    assert_eq!(copied, Copied::default());
}

#[test]
fn a_password_managers_mark_and_a_change_meanwhile_conceal() {
    let copied = read(
        &copy(&[("text/plain", b"hunter2"), (CONCEALED, b"secret")]),
        soon(),
    )
    .unwrap();
    assert!(copied.concealed);
    let changing = copy(&[("text/plain", b"a")]);
    *changing.changes.lock().unwrap() = vec![2, 1];
    assert!(read(&changing, soon()).unwrap().concealed);
}

#[test]
fn an_offer_is_read_back_as_it_was_given() {
    let text = "Mật khẩu".as_bytes();
    for (mark, concealed) in [
        (Some(Mark::Mac), true),
        (Some(Mark::Host), false),
        (None, false),
    ] {
        let offer = offer(&Given {
            concealed,
            text: Some(text),
            pixels: Some((2, 2, &BGRA)),
            ..given(mark)
        })
        .unwrap()
        .unwrap();
        let types: Vec<(&'static str, &[u8])> = [
            PNG, TEXTS[0], TEXTS[1], TEXTS[2], CONCEALED, FROM_HOST, FROM_MAC,
        ]
        .into_iter()
        .filter_map(|kind| {
            offer
                .types
                .iter()
                .find(|(offered, _)| offered == kind)
                .map(|(_, bytes)| (kind, &bytes[..]))
        })
        .collect();
        assert_eq!(types.len(), offer.types.len());
        let copied = read(&copy(&types), soon()).unwrap();
        assert_eq!((copied.mark, copied.concealed), (mark, concealed));
        assert_eq!(copied.text, Some(Text::Bytes(text.to_vec())));
        assert_eq!(
            copied.picture,
            Some(Picture::Pixels {
                width: 2,
                height: 2,
                bgra: BGRA.to_vec()
            })
        );
    }
}

#[test]
fn files_are_offered_alone_in_both_lists() {
    let paths: [&[u8]; 2] = ["/home/me/Ghi chú 1.txt".as_bytes(), b"/home/me/b#%.txt"];
    let offer = offer(&Given {
        text: Some(b"names"),
        files: Some(&paths),
        ..given(Some(Mark::Mac))
    })
    .unwrap()
    .unwrap();
    let kinds: Vec<&str> = offer.types.iter().map(|(kind, _)| kind.as_str()).collect();
    assert_eq!(kinds, [URI_LIST, COPIED_FILES, FROM_MAC]);
    assert_eq!(
        std::str::from_utf8(&offer.types[0].1).unwrap(),
        "file:///home/me/Ghi%20ch%C3%BA%201.txt\r\nfile:///home/me/b%23%25.txt\r\n"
    );
    assert_eq!(
        std::str::from_utf8(&offer.types[1].1).unwrap(),
        "copy\nfile:///home/me/Ghi%20ch%C3%BA%201.txt\nfile:///home/me/b%23%25.txt"
    );
    for (index, parse) in [files::of_uri_list as fn(&[u8]) -> _, files::of_copied_files]
        .into_iter()
        .enumerate()
    {
        assert_eq!(
            parse(&offer.types[index].1),
            Some(paths.map(<[u8]>::to_vec).to_vec())
        );
    }
}

#[test]
fn nothing_to_offer_clears() {
    assert_eq!(offer(&given(Some(Mark::Host))).unwrap(), None);
    assert_eq!(
        offer(&Given {
            files: Some(&[]),
            ..given(None)
        })
        .unwrap(),
        None
    );
    let empty = offer(&Given {
        text: Some(b""),
        ..given(None)
    })
    .unwrap();
    assert!(empty.is_some(), "empty text is text");
}

#[test]
fn a_list_names_files_of_this_machine_only() {
    let read = |list: &str| files::of_uri_list(list.as_bytes());
    let one = |path: &str| Some(vec![path.as_bytes().to_vec()]);
    assert_eq!(read("# from a browser\r\nfile:///a%20b\r\n"), one("/a b"));
    assert_eq!(read("FILE://localhost/a/"), one("/a"));
    assert_eq!(read("file:/a"), one("/a"));
    assert_eq!(
        files::of_uri_list(b"file:///%FF"),
        Some(vec![b"/\xFF".to_vec()])
    );
    for list in [
        "",
        "# nothing\r\n",
        "file://server/share/a",
        "file://a",
        "file:a",
        "file:///a%0",
        "file:///a%zz",
        "file:///a%00b",
        "smb://server/a",
        "file:///a\r\nhttps://example.com/",
        "/home/me/a",
    ] {
        assert_eq!(read(list), None, "{list}");
    }
    assert_eq!(read(&format!("file:///{}", "a".repeat(5000))), None);
    let many = "file:///a\n".repeat(5000);
    assert_eq!(read(&many).unwrap().len(), files::MAX_LISTED);
}

#[test]
fn a_cut_is_taken_as_a_copy() {
    let expected = Some(vec![b"/a".to_vec(), b"/b".to_vec()]);
    for list in ["copy\nfile:///a\nfile:///b", "cut\nfile:///a\nfile:///b\0"] {
        assert_eq!(files::of_copied_files(list.as_bytes()), expected);
    }
    assert_eq!(files::of_copied_files(b"file:///a"), None);
    assert_eq!(files::of_copied_files(b"copy"), None);
}

fn png_of(
    color: png::ColorType,
    depth: png::BitDepth,
    palette: Option<&[u8]>,
    rows: &[u8],
) -> Vec<u8> {
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, 2, 1);
    encoder.set_color(color);
    encoder.set_depth(depth);
    if let Some(palette) = palette {
        encoder.set_palette(palette.to_vec());
    }
    let mut writer = encoder.write_header().unwrap();
    writer.write_image_data(rows).unwrap();
    writer.finish().unwrap();
    bytes
}

#[test]
fn every_kind_of_png_becomes_premultiplied_pixels() {
    use png::{BitDepth, ColorType};
    let pixels = |png: &[u8]| match picture::decode(png) {
        Some(Picture::Pixels { bgra, .. }) => bgra,
        other => panic!("{other:?}"),
    };
    let red_blue = [0, 0, 255, 255, 255, 0, 0, 255];
    let rgb = png_of(
        ColorType::Rgb,
        BitDepth::Eight,
        None,
        &[255, 0, 0, 0, 0, 255],
    );
    assert_eq!(pixels(&rgb), red_blue);
    let deep = png_of(
        ColorType::Rgb,
        BitDepth::Sixteen,
        None,
        &[255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255],
    );
    assert_eq!(pixels(&deep), red_blue);
    let indexed = png_of(
        ColorType::Indexed,
        BitDepth::One,
        Some(&[255, 0, 0, 0, 0, 255]),
        &[0b0100_0000],
    );
    assert_eq!(pixels(&indexed), red_blue);
    let half = png_of(
        ColorType::Rgba,
        BitDepth::Eight,
        None,
        &[255, 0, 0, 128, 9, 9, 9, 0],
    );
    assert_eq!(pixels(&half), [0, 0, 128, 128, 0, 0, 0, 0]);
    let grey = png_of(ColorType::Grayscale, BitDepth::Eight, None, &[7, 200]);
    assert_eq!(pixels(&grey), [7, 7, 7, 255, 200, 200, 200, 255]);
}

#[test]
fn a_png_past_the_limits_or_damaged_is_not_decoded() {
    let good = picture::encode(2, 2, &BGRA).unwrap();
    assert_eq!(picture::size(&good), Some((2, 2)));
    let mut wide = good.clone();
    wide[16..20].copy_from_slice(&20_000u32.to_be_bytes());
    assert_eq!(
        picture::decode(&wide),
        Some(Picture::TooLarge {
            width: 20_000,
            height: 2
        })
    );
    let mut lying = good.clone();
    lying[20..24].copy_from_slice(&3u32.to_be_bytes());
    for bad in [&good[..40], &lying, b"GIF89a", &[]] {
        assert_eq!(picture::decode(bad), None);
    }
    let large = Fake {
        types: vec![(PNG, [good, vec![0; MAX_PNG as usize]].concat())],
        ..Fake::default()
    };
    assert_eq!(
        read(&large, soon()).unwrap().picture,
        Some(Picture::TooLarge {
            width: 2,
            height: 2
        })
    );
}
