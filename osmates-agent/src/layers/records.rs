// A layer's tar, entry by entry, as Go's archive/tar reads it for the container runtimes. The tar crate reads the header
// blocks; it splits pax records at line feeds, which a binary attribute may hold, so they are read here by their length.

use std::io::{self, Read};

use tar::{EntryType, Header};

use super::{invalid, time};

const BLOCK: usize = 512;
// Of a pax header or a GNU long name.
const MOST_METADATA: u64 = 1 << 20;
const XATTR: &[u8] = b"SCHILY.xattr.";

#[derive(Debug)]
pub struct Record {
    pub kind: EntryType,
    pub name: Vec<u8>,
    pub link: Option<Vec<u8>>,
    pub owner: u64,
    pub group: u64,
    pub mode: u32,
    // Seconds and nanoseconds.
    pub modified: (i64, i64),
    // Major and minor.
    pub device: (u32, u32),
    pub extended: Vec<(Vec<u8>, Vec<u8>)>,
}

// Reading it gives the content of the record `next` gave last.
pub struct Records<R> {
    inner: R,
    content: u64,
    padding: u64,
}

#[derive(Default)]
struct Overrides {
    name: Option<Vec<u8>>,
    link: Option<Vec<u8>>,
    owner: Option<u64>,
    group: Option<u64>,
    size: Option<u64>,
    modified: Option<(i64, i64)>,
    extended: Vec<(Vec<u8>, Vec<u8>)>,
}

impl<R: Read> Records<R> {
    pub fn new(inner: R) -> Records<R> {
        Records {
            inner,
            content: 0,
            padding: 0,
        }
    }

    pub fn next(&mut self) -> io::Result<Option<Record>> {
        let mut said = Overrides::default();
        loop {
            self.skip()?;
            let Some(header) = self.header()? else {
                return Ok(None);
            };
            let size = header.entry_size()?;
            match header.entry_type() {
                EntryType::XHeader => said.read(&self.metadata(size)?)?,
                EntryType::GNULongName => said.name = Some(text(self.metadata(size)?)),
                EntryType::GNULongLink => said.link = Some(text(self.metadata(size)?)),
                EntryType::XGlobalHeader => self.hold(size),
                kind => return self.record(&header, kind, size, said).map(Some),
            }
        }
    }

    fn record(
        &mut self,
        header: &Header,
        kind: EntryType,
        size: u64,
        said: Overrides,
    ) -> io::Result<Record> {
        let name = said
            .name
            .unwrap_or_else(|| header.path_bytes().into_owned());
        let kind = match kind {
            // Before ustar a folder was a file whose name ends in a slash.
            EntryType::Regular if name.ends_with(b"/") => EntryType::Directory,
            kind => kind,
        };
        let link = said
            .link
            .or_else(|| header.link_name_bytes().map(|link| link.into_owned()));
        let has_content = matches!(kind, EntryType::Regular | EntryType::Continuous);
        self.hold(if has_content {
            said.size.unwrap_or(size)
        } else {
            0
        });
        Ok(Record {
            kind,
            name,
            link,
            owner: said.owner.map_or_else(|| header.uid(), Ok)?,
            group: said.group.map_or_else(|| header.gid(), Ok)?,
            mode: header.mode()?,
            modified: said
                .modified
                .map_or_else(|| header.mtime().map(|at| (at as i64, 0)), Ok)?,
            // Empty in any other entry.
            device: if matches!(kind, EntryType::Char | EntryType::Block) {
                (
                    header.device_major()?.unwrap_or_default(),
                    header.device_minor()?.unwrap_or_default(),
                )
            } else {
                (0, 0)
            },
            extended: said.extended,
        })
    }

    // None at the archive's end: a block of zeros, or no block at all.
    fn header(&mut self) -> io::Result<Option<Header>> {
        let mut header = Header::new_old();
        let block = header.as_mut_bytes();
        let mut filled = 0;
        while filled < BLOCK {
            match self.inner.read(&mut block[filled..]) {
                Ok(0) if filled == 0 => return Ok(None),
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(count) => filled += count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
        if block.iter().all(|&byte| byte == 0) {
            return Ok(None);
        }
        let sum: u32 = block[..148]
            .iter()
            .chain(&block[156..])
            .map(|&byte| u32::from(byte))
            .sum::<u32>()
            + 8 * u32::from(b' ');
        if header.cksum()? != sum {
            return Err(invalid("a header with a wrong checksum".into()));
        }
        Ok(Some(header))
    }

    fn metadata(&mut self, size: u64) -> io::Result<Vec<u8>> {
        if size > MOST_METADATA {
            return Err(invalid(format!("an entry with {size} bytes of metadata")));
        }
        self.hold(size);
        let mut data = Vec::with_capacity(size as usize);
        self.read_to_end(&mut data)?;
        Ok(data)
    }

    fn hold(&mut self, size: u64) {
        self.content = size;
        self.padding = size.wrapping_neg() % BLOCK as u64;
    }

    fn skip(&mut self) -> io::Result<()> {
        io::copy(self, &mut io::sink())?;
        let padding = std::mem::take(&mut self.padding);
        io::copy(&mut self.inner.by_ref().take(padding), &mut io::sink())?;
        Ok(())
    }
}

impl<R: Read> Read for Records<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let most = buffer
            .len()
            .min(usize::try_from(self.content).unwrap_or(usize::MAX));
        if most == 0 {
            return Ok(0);
        }
        let count = self.inner.read(&mut buffer[..most])?;
        if count == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        self.content -= count as u64;
        Ok(count)
    }
}

impl Overrides {
    // `<length> <key>=<value>\n`, where the length counts the whole record.
    fn read(&mut self, mut data: &[u8]) -> io::Result<()> {
        let malformed = || invalid("a malformed pax header".into());
        while !data.is_empty() {
            let space = data
                .iter()
                .position(|&byte| byte == b' ')
                .ok_or_else(malformed)?;
            let length: usize = number(&data[..space]).ok_or_else(malformed)?;
            let record = data.get(space + 1..length).ok_or_else(malformed)?;
            let record = record.strip_suffix(b"\n").ok_or_else(malformed)?;
            let equals = record
                .iter()
                .position(|&byte| byte == b'=')
                .ok_or_else(malformed)?;
            self.take(&record[..equals], &record[equals + 1..])
                .ok_or_else(malformed)??;
            data = &data[length..];
        }
        Ok(())
    }

    fn take(&mut self, key: &[u8], value: &[u8]) -> Option<io::Result<()>> {
        match key {
            // An empty value leaves the header's.
            b"path" | b"linkpath" | b"size" | b"uid" | b"gid" | b"mtime" if value.is_empty() => {}
            b"path" => self.name = Some(value.to_vec()),
            b"linkpath" => self.link = Some(value.to_vec()),
            b"size" => self.size = Some(number(value)?),
            b"uid" => self.owner = Some(number(value)?),
            b"gid" => self.group = Some(number(value)?),
            b"mtime" => self.modified = Some(time(std::str::from_utf8(value).ok()?)?),
            key if key.starts_with(b"GNU.sparse.") => {
                return Some(Err(invalid("a sparse file".into())));
            }
            key => {
                if let Some(name) = key.strip_prefix(XATTR) {
                    self.extended.push((name.to_vec(), value.to_vec()));
                }
            }
        }
        Some(Ok(()))
    }
}

fn number<T: std::str::FromStr>(text: &[u8]) -> Option<T> {
    std::str::from_utf8(text).ok()?.parse().ok()
}

// A GNU long name ends in a NUL.
fn text(mut data: Vec<u8>) -> Vec<u8> {
    if let Some(end) = data.iter().position(|&byte| byte == 0) {
        data.truncate(end);
    }
    data
}

#[cfg(test)]
mod tests {
    use tar::Builder;

    use super::*;

    fn header(kind: EntryType, size: u64) -> Header {
        let mut header = Header::new_ustar();
        header.set_entry_type(kind);
        header.set_mode(0o644);
        header.set_uid(1);
        header.set_gid(2);
        header.set_mtime(3);
        header.set_size(size);
        header
    }

    fn pax(records: &[(&str, &[u8])]) -> Vec<u8> {
        let mut data = Vec::new();
        for (key, value) in records {
            let rest = key.len() + value.len() + 3;
            let mut length = rest + rest.to_string().len();
            length = rest + length.to_string().len();
            data.extend_from_slice(format!("{length} {key}=").as_bytes());
            data.extend_from_slice(value);
            data.push(b'\n');
        }
        data
    }

    fn archive(pax: &[u8], content: &[u8]) -> Vec<u8> {
        let mut builder = Builder::new(Vec::new());
        let mut extension = header(EntryType::XHeader, pax.len() as u64);
        builder.append_data(&mut extension, "pax", pax).unwrap();
        let mut file = header(EntryType::Regular, content.len() as u64);
        builder.append_data(&mut file, "short", content).unwrap();
        builder.into_inner().unwrap()
    }

    #[test]
    fn an_attribute_may_hold_a_line_feed() {
        let value = [1, 0, 0, 2, b'\n', 4, b'=', 0];
        let data = archive(
            &pax(&[
                ("SCHILY.xattr.security.capability", &value),
                ("mtime", b"12.5"),
                ("path", b"long/name"),
                ("uid", b"3000000"),
                ("gid", b""),
            ]),
            b"text",
        );
        let mut records = Records::new(data.as_slice());
        let record = records.next().unwrap().unwrap();
        assert_eq!(record.name, b"long/name");
        assert_eq!((record.owner, record.group), (3_000_000, 2));
        assert_eq!(record.modified, (12, 500_000_000));
        assert_eq!(
            record.extended,
            [(b"security.capability".to_vec(), value.to_vec())]
        );
        let mut content = Vec::new();
        records.read_to_end(&mut content).unwrap();
        assert_eq!(content, b"text");
        assert!(records.next().unwrap().is_none());
    }

    #[test]
    fn a_record_left_unread_is_skipped_and_one_cut_short_is_refused() {
        let mut builder = Builder::new(Vec::new());
        for name in ["a", "b"] {
            let mut file = header(EntryType::Regular, 700);
            builder
                .append_data(&mut file, name, [7; 700].as_slice())
                .unwrap();
        }
        let data = builder.into_inner().unwrap();
        let mut records = Records::new(data.as_slice());
        assert_eq!(records.next().unwrap().unwrap().name, b"a");
        assert_eq!(records.next().unwrap().unwrap().name, b"b");
        assert!(records.next().unwrap().is_none());
        let mut cut = Records::new(&data[..600]);
        cut.next().unwrap();
        assert!(cut.next().is_err());
    }

    #[test]
    fn a_folder_has_no_content_whatever_its_size_says() {
        let mut builder = Builder::new(Vec::new());
        let mut folder = header(EntryType::Directory, 4096);
        folder.set_path("folder/").unwrap();
        folder.set_cksum();
        builder.append(&folder, io::empty()).unwrap();
        let mut file = header(EntryType::Regular, 1);
        builder
            .append_data(&mut file, "after", b"1".as_slice())
            .unwrap();
        let data = builder.into_inner().unwrap();
        let mut records = Records::new(data.as_slice());
        assert_eq!(records.next().unwrap().unwrap().kind, EntryType::Directory);
        assert_eq!(records.next().unwrap().unwrap().name, b"after");
    }

    #[test]
    fn what_cannot_be_read_is_refused() {
        for pax in [
            &b"5 a=b"[..],
            b"99 a=b\n",
            b"6 a:b\n",
            b"x a=b\n",
            b"9 size=x\n",
        ] {
            let data = archive(pax, b"");
            assert!(Records::new(data.as_slice()).next().is_err(), "{pax:?}");
        }
        let sparse = archive(&pax(&[("GNU.sparse.major", b"1")]), b"");
        assert!(Records::new(sparse.as_slice()).next().is_err());
        let mut wrong = archive(b"", b"");
        wrong[0] ^= 1;
        assert!(Records::new(wrong.as_slice()).next().is_err());
    }
}
