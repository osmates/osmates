// The DHCP client's messages for a container machine, whose image brings no client (ADR-0303, RFC 2131, RFC 2132). The
// kernel's own `ip=dhcp` takes one lease and never renews it. A reply is read only for its exchange's id and card, and
// no length in it is trusted.

use std::net::Ipv4Addr;

pub const CLIENT_PORT: u16 = 68;
pub const SERVER_PORT: u16 = 67;
// RFC 2131 2: a client takes at least this much.
pub const MAX_MESSAGE: usize = 1500;

// RFC 1542 2.1: relays and servers may drop a shorter one.
const MIN_MESSAGE: usize = 300;

const HEADER: usize = 236;
const COOKIE: [u8; 4] = [99, 130, 83, 99];
const BROADCAST: u8 = 0x80;
const MAX_SERVERS: usize = 3;
const MAX_DOMAIN: usize = 253;

const PAD: u8 = 0;
const MASK: u8 = 1;
const ROUTER: u8 = 3;
const NAME_SERVERS: u8 = 6;
const DOMAIN: u8 = 15;
const REQUESTED: u8 = 50;
const LEASE: u8 = 51;
const KIND: u8 = 53;
const SERVER: u8 = 54;
const PARAMETERS: u8 = 55;
const MAX_SIZE: u8 = 57;
const RENEW: u8 = 58;
const REBIND: u8 = 59;
const END: u8 = 255;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ask {
    Discover,
    // An offer taken, by its server.
    Select { address: Ipv4Addr, server: Ipv4Addr },
    // The lease held, to its server or to any.
    Extend { address: Ipv4Addr },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Offer,
    Ack,
    Nak,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reply {
    pub kind: Kind,
    pub address: Ipv4Addr,
    pub server: Option<Ipv4Addr>,
    pub mask: Option<Ipv4Addr>,
    pub router: Option<Ipv4Addr>,
    pub name_servers: Vec<Ipv4Addr>,
    pub domain: Option<String>,
    // Seconds.
    pub lease: Option<u32>,
    pub renew: Option<u32>,
    pub rebind: Option<u32>,
}

impl Reply {
    // RFC 2131 4.4.5: half the lease and 7/8 of it, when the server says nothing that fits it.
    pub fn times(&self) -> Option<Times> {
        let lease = self.lease.filter(|&lease| lease > 0)?;
        let eighth = lease - lease / 8;
        let rebind = self
            .rebind
            .filter(|&at| at > 0 && at < lease)
            .unwrap_or(eighth);
        let renew = self
            .renew
            .filter(|&at| at > 0 && at < rebind)
            .unwrap_or((lease / 2).min(rebind));
        Some(Times {
            renew,
            rebind,
            lease,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Times {
    pub renew: u32,
    pub rebind: u32,
    pub lease: u32,
}

pub fn message(exchange: u32, card: [u8; 6], ask: Ask) -> Vec<u8> {
    let mut bytes = vec![0; HEADER];
    bytes[0] = 1;
    bytes[1] = 1;
    bytes[2] = 6;
    bytes[4..8].copy_from_slice(&exchange.to_be_bytes());
    match ask {
        // Without an address of its own the guest takes answers sent to everyone.
        Ask::Discover | Ask::Select { .. } => bytes[10] = BROADCAST,
        Ask::Extend { address } => bytes[12..16].copy_from_slice(&address.octets()),
    }
    bytes[28..34].copy_from_slice(&card);
    bytes.extend_from_slice(&COOKIE);
    let kind = if ask == Ask::Discover { 1 } else { 3 };
    bytes.extend_from_slice(&[KIND, 1, kind]);
    if let Ask::Select { address, server } = ask {
        bytes.extend_from_slice(&[REQUESTED, 4]);
        bytes.extend_from_slice(&address.octets());
        bytes.extend_from_slice(&[SERVER, 4]);
        bytes.extend_from_slice(&server.octets());
    }
    bytes.extend_from_slice(&[MAX_SIZE, 2]);
    bytes.extend_from_slice(&(MAX_MESSAGE as u16).to_be_bytes());
    let parameters = [MASK, ROUTER, NAME_SERVERS, DOMAIN, LEASE, RENEW, REBIND];
    bytes.extend_from_slice(&[PARAMETERS, parameters.len() as u8]);
    bytes.extend_from_slice(&parameters);
    bytes.push(END);
    bytes.resize(bytes.len().max(MIN_MESSAGE), PAD);
    bytes
}

// None for what isn't a reply to this exchange.
pub fn reply(bytes: &[u8], exchange: u32, card: [u8; 6]) -> Option<Reply> {
    let header = bytes.get(..HEADER)?;
    if header[0] != 2
        || header[1] != 1
        || header[2] != 6
        || header[4..8] != exchange.to_be_bytes()
        || header[28..34] != card
        || bytes.get(HEADER..HEADER + 4)? != COOKIE
    {
        return None;
    }
    let mut kind = None;
    let mut reply = Reply {
        kind: Kind::Nak,
        address: Ipv4Addr::new(header[16], header[17], header[18], header[19]),
        server: None,
        mask: None,
        router: None,
        name_servers: Vec::new(),
        domain: None,
        lease: None,
        renew: None,
        rebind: None,
    };
    let mut rest = &bytes[HEADER + 4..];
    while let Some((&code, after)) = rest.split_first() {
        if code == PAD {
            rest = after;
            continue;
        }
        if code == END {
            break;
        }
        let (&length, after) = after.split_first()?;
        let value = after.get(..usize::from(length))?;
        rest = &after[usize::from(length)..];
        match code {
            KIND => {
                kind = match value {
                    [2] => Some(Kind::Offer),
                    [5] => Some(Kind::Ack),
                    [6] => Some(Kind::Nak),
                    _ => return None,
                }
            }
            SERVER => reply.server = address(value),
            MASK => reply.mask = address(value).filter(|mask| is_mask(*mask)),
            ROUTER => reply.router = value.get(..4).and_then(address),
            NAME_SERVERS => {
                reply.name_servers = value
                    .as_chunks()
                    .0
                    .iter()
                    .map(|octets: &[u8; 4]| Ipv4Addr::from(*octets))
                    .take(MAX_SERVERS)
                    .collect();
            }
            DOMAIN => reply.domain = domain(value),
            LEASE => reply.lease = number(value),
            RENEW => reply.renew = number(value),
            REBIND => reply.rebind = number(value),
            _ => {}
        }
    }
    reply.kind = kind?;
    (reply.kind == Kind::Nak || is_host(reply.address)).then_some(reply)
}

fn address(value: &[u8]) -> Option<Ipv4Addr> {
    let octets: [u8; 4] = value.try_into().ok()?;
    Some(Ipv4Addr::from(octets))
}

fn number(value: &[u8]) -> Option<u32> {
    Some(u32::from_be_bytes(value.try_into().ok()?))
}

fn is_mask(mask: Ipv4Addr) -> bool {
    let bits = u32::from(mask);
    bits != 0 && bits.leading_ones() + bits.trailing_zeros() == 32
}

fn is_host(address: Ipv4Addr) -> bool {
    !address.is_unspecified()
        && !address.is_loopback()
        && !address.is_multicast()
        && !address.is_broadcast()
}

// It goes into resolv.conf, so it is a host name and nothing else.
fn domain(value: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(value).ok()?.trim_end_matches('\0');
    let fits = (1..=MAX_DOMAIN).contains(&text.len())
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'.');
    fits.then(|| text.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    const CARD: [u8; 6] = [0x52, 0x54, 0, 1, 2, 3];
    const EXCHANGE: u32 = 0x0102_0304;

    fn answer(options: &[u8]) -> Vec<u8> {
        let mut bytes = message(EXCHANGE, CARD, Ask::Discover);
        bytes.truncate(HEADER + 4);
        bytes[0] = 2;
        bytes[16..20].copy_from_slice(&[192, 168, 64, 7]);
        bytes.extend_from_slice(options);
        bytes
    }

    #[test]
    fn an_ack_gives_the_lease() {
        let bytes = answer(&[
            53, 1, 5, 54, 4, 192, 168, 64, 1, 1, 4, 255, 255, 255, 0, 0, 3, 4, 192, 168, 64, 1, 6,
            8, 192, 168, 64, 1, 1, 1, 1, 1, 15, 3, b'l', b'a', b'n', 51, 4, 0, 0, 14, 16, 255,
        ]);
        let reply = reply(&bytes, EXCHANGE, CARD).unwrap();
        assert_eq!(reply.kind, Kind::Ack);
        assert_eq!(reply.address, Ipv4Addr::new(192, 168, 64, 7));
        assert_eq!(reply.server, Some(Ipv4Addr::new(192, 168, 64, 1)));
        assert_eq!(reply.mask, Some(Ipv4Addr::new(255, 255, 255, 0)));
        assert_eq!(reply.router, Some(Ipv4Addr::new(192, 168, 64, 1)));
        assert_eq!(reply.name_servers.len(), 2);
        assert_eq!(reply.domain.as_deref(), Some("lan"));
        assert_eq!(
            reply.times(),
            Some(Times {
                renew: 1800,
                rebind: 3150,
                lease: 3600
            })
        );
    }

    #[test]
    fn a_reply_to_another_exchange_or_card_is_none() {
        let bytes = answer(&[53, 1, 5, 255]);
        assert!(reply(&bytes, EXCHANGE, CARD).is_some());
        assert_eq!(reply(&bytes, EXCHANGE + 1, CARD), None);
        assert_eq!(reply(&bytes, EXCHANGE, [0; 6]), None);
        let request = message(EXCHANGE, CARD, Ask::Discover);
        assert_eq!(reply(&request, EXCHANGE, CARD), None);
    }

    #[test]
    fn a_reply_cut_short_is_none() {
        let bytes = answer(&[53, 1, 5, 51, 4, 0, 0, 14, 16]);
        for length in 0..bytes.len() {
            let cut = reply(&bytes[..length], EXCHANGE, CARD);
            assert!(cut.is_none() || cut.unwrap().lease.is_none());
        }
        assert_eq!(
            reply(&answer(&[53, 1, 5, 51, 200, 0]), EXCHANGE, CARD),
            None
        );
    }

    #[test]
    fn a_domain_that_could_add_a_line_is_left_out() {
        let bytes = answer(&[53, 1, 5, 15, 5, b'a', b'\n', b'b', b' ', b'c', 255]);
        assert_eq!(reply(&bytes, EXCHANGE, CARD).unwrap().domain, None);
    }

    #[test]
    fn times_outside_the_lease_fall_back() {
        let bytes = answer(&[
            53, 1, 5, 51, 4, 0, 0, 0, 100, 58, 4, 0, 0, 1, 0, 59, 4, 0, 0, 1, 0, 255,
        ]);
        assert_eq!(
            reply(&bytes, EXCHANGE, CARD).unwrap().times(),
            Some(Times {
                renew: 50,
                rebind: 88,
                lease: 100
            })
        );
        let none = answer(&[53, 1, 5, 51, 4, 0, 0, 0, 0, 255]);
        assert_eq!(reply(&none, EXCHANGE, CARD).unwrap().times(), None);
    }

    #[test]
    fn a_request_names_its_offer_and_an_extension_its_address() {
        let select = message(
            EXCHANGE,
            CARD,
            Ask::Select {
                address: Ipv4Addr::new(10, 0, 0, 2),
                server: Ipv4Addr::new(10, 0, 0, 1),
            },
        );
        assert_eq!(select[10], BROADCAST);
        assert!(select.windows(6).any(|part| part == [50, 4, 10, 0, 0, 2]));
        assert!(select.windows(6).any(|part| part == [54, 4, 10, 0, 0, 1]));
        let extend = message(
            EXCHANGE,
            CARD,
            Ask::Extend {
                address: Ipv4Addr::new(10, 0, 0, 2),
            },
        );
        assert_eq!(extend[10], 0);
        assert_eq!(extend[12..16], [10, 0, 0, 2]);
        assert!(!extend.windows(2).any(|part| part == [50, 4]));
    }
}
