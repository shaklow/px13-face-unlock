//! Session protocol between braun (`org.braun.Camera1`) and one client, over
//! the SOCK_SEQPACKET socket `Connect` returns: one message per packet,
//! little-endian, first byte its kind. File descriptors travel beside a
//! message; previews arrive in memory braun shares when a camera opens, in
//! slots the client hands back once it has read them.
//!
//! Adapted from denialwm/phonewave `services/camera/braun/src/proto.rs`
//! (MIT licensed). Only the client side used by gaze-bridge is kept.

use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};

pub const NAME: &str = "org.braun";
pub const PATH: &str = "/org/braun";
pub const INTERFACE: &str = "org.braun.Camera1";

/// What a client asks.
#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    /// Open camera `id`, closing the one open.
    Open(String),
    /// Close the open camera.
    Close,
    /// The client has read the frame in this slot.
    Release(u32),
}

/// What braun says. Replies this bridge does not need (photo progress) are
/// decoded as `Other` and ignored.
#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    /// The camera is open. Frames come in `slots` slots of `slot_bytes` each
    /// in the memory beside this message; the camera's frame is `width` x
    /// `height` upright.
    Opened {
        width: u32,
        height: u32,
        slots: u32,
        slot_bytes: u32,
    },
    /// A preview in `slot`: BGRA (bytes B, G, R, A), `width` x `height`.
    Frame {
        slot: u32,
        width: u32,
        height: u32,
    },
    /// Photo `shot` failed, or, for 0, the camera did: it is closed.
    Failed(u32, String),
    Other,
}

const MAX_MESSAGE: usize = 4096;
const MAX_FDS: usize = 3;

struct Reader<'a>(&'a [u8]);

impl Reader<'_> {
    fn take<const N: usize>(&mut self) -> Option<[u8; N]> {
        let (head, rest) = self.0.split_at_checked(N)?;
        self.0 = rest;
        head.try_into().ok()
    }

    fn u32(&mut self) -> Option<u32> {
        self.take().map(u32::from_le_bytes)
    }

    fn u64(&mut self) -> Option<u64> {
        self.take().map(u64::from_le_bytes)
    }

    fn rest(&mut self) -> String {
        String::from_utf8_lossy(std::mem::take(&mut self.0)).into_owned()
    }
}

impl Request {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self {
            Request::Open(id) => {
                out.push(1);
                out.extend_from_slice(id.as_bytes());
            }
            Request::Close => out.push(2),
            Request::Release(slot) => {
                out.push(6);
                out.extend_from_slice(&slot.to_le_bytes());
            }
        }
        out
    }
}

impl Reply {
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let (&kind, rest) = bytes.split_first()?;
        let mut reader = Reader(rest);
        Some(match kind {
            1 => {
                let width = reader.u32()?;
                let height = reader.u32()?;
                let _lens = reader.take::<1>()?;
                let slots = reader.u32()?;
                let slot_bytes = reader.u32()?;
                Reply::Opened {
                    width,
                    height,
                    slots,
                    slot_bytes,
                }
            }
            2 => {
                let slot = reader.u32()?;
                let width = reader.u32()?;
                let height = reader.u32()?;
                let _sequence = reader.u64()?;
                Reply::Frame {
                    slot,
                    width,
                    height,
                }
            }
            3 | 4 => Reply::Other,
            5 => Reply::Failed(reader.u32()?, reader.rest()),
            _ => return None,
        })
    }
}

/// Room for `MAX_FDS` descriptors of ancillary data, aligned for cmsghdr.
#[repr(C, align(8))]
struct Control([u8; 64]);

/// Sends one message with `fds` beside it.
pub fn send(socket: BorrowedFd<'_>, bytes: &[u8], fds: &[BorrowedFd<'_>]) -> io::Result<()> {
    assert!(fds.len() <= MAX_FDS);
    let mut iov = libc::iovec {
        iov_base: bytes.as_ptr() as *mut libc::c_void,
        iov_len: bytes.len(),
    };
    let mut control = Control([0; 64]);
    // SAFETY: an all-zero msghdr is valid; the pointers set below outlive
    // the call.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut iov;
    message.msg_iovlen = 1;
    if !fds.is_empty() {
        let size = std::mem::size_of_val(fds) as u32;
        // SAFETY: the control buffer holds one header and `MAX_FDS` fds.
        unsafe {
            message.msg_control = control.0.as_mut_ptr().cast();
            message.msg_controllen = libc::CMSG_SPACE(size) as _;
            let header = libc::CMSG_FIRSTHDR(&message);
            (*header).cmsg_level = libc::SOL_SOCKET;
            (*header).cmsg_type = libc::SCM_RIGHTS;
            (*header).cmsg_len = libc::CMSG_LEN(size) as _;
            let data = libc::CMSG_DATA(header).cast::<RawFd>();
            for (index, fd) in fds.iter().enumerate() {
                data.add(index).write_unaligned(fd.as_raw_fd());
            }
        }
    }
    loop {
        // SAFETY: `message` describes valid buffers.
        let sent = unsafe { libc::sendmsg(socket.as_raw_fd(), &message, libc::MSG_NOSIGNAL) };
        if sent >= 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

/// Takes the next message and the descriptors beside it. Without `wait`,
/// `None` when no message is there. The peer leaving is `UnexpectedEof`.
pub fn recv(socket: BorrowedFd<'_>, wait: bool) -> io::Result<Option<(Vec<u8>, Vec<OwnedFd>)>> {
    let mut bytes = vec![0u8; MAX_MESSAGE];
    let mut iov = libc::iovec {
        iov_base: bytes.as_mut_ptr().cast(),
        iov_len: bytes.len(),
    };
    let mut control = Control([0; 64]);
    // SAFETY: an all-zero msghdr is valid; the pointers set below outlive
    // the call.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut iov;
    message.msg_iovlen = 1;
    message.msg_control = control.0.as_mut_ptr().cast();
    message.msg_controllen = control.0.len() as _;
    let flags = libc::MSG_CMSG_CLOEXEC | if wait { 0 } else { libc::MSG_DONTWAIT };
    let length = loop {
        // SAFETY: `message` describes valid buffers.
        let length = unsafe { libc::recvmsg(socket.as_raw_fd(), &mut message, flags) };
        if length >= 0 {
            break length as usize;
        }
        let error = io::Error::last_os_error();
        match error.kind() {
            io::ErrorKind::Interrupted => continue,
            io::ErrorKind::WouldBlock if !wait => return Ok(None),
            _ => return Err(error),
        }
    };
    let mut fds = Vec::new();
    // SAFETY: walks the control messages recvmsg wrote.
    unsafe {
        let mut header = libc::CMSG_FIRSTHDR(&message);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let data = libc::CMSG_DATA(header).cast::<RawFd>();
                let count = ((*header).cmsg_len as usize - libc::CMSG_LEN(0) as usize)
                    / size_of::<RawFd>();
                for index in 0..count {
                    fds.push(OwnedFd::from_raw_fd(data.add(index).read_unaligned()));
                }
            }
            header = libc::CMSG_NXTHDR(&message, header);
        }
    }
    if length == 0 && fds.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "the other side left",
        ));
    }
    bytes.truncate(length);
    Ok(Some((bytes, fds)))
}

/// Memory shared between braun and its client: the preview slots.
pub struct Shared {
    data: *mut u8,
    length: usize,
    _fd: OwnedFd,
}

// The memory is plain bytes written by braun and read by this process.
unsafe impl Send for Shared {}

impl Shared {
    /// The client's read-only view of memory braun shared, `length` bytes.
    pub fn open(fd: OwnedFd, length: usize) -> io::Result<Self> {
        // SAFETY: maps `length` bytes of the memfd.
        let data = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                length,
                libc::PROT_READ,
                libc::MAP_SHARED,
                fd.as_raw_fd(),
                0,
            )
        };
        if data == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            data: data.cast(),
            length,
            _fd: fd,
        })
    }

    /// `length` bytes from `offset`, if the memory has them.
    pub fn read(&self, offset: usize, length: usize) -> Option<&[u8]> {
        (offset.checked_add(length)? <= self.length)
            // SAFETY: within the mapping.
            .then(|| unsafe { std::slice::from_raw_parts(self.data.add(offset), length) })
    }
}
