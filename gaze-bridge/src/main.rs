//! gaze-bridge: relays the front camera's preview from braun (the Denial /
//! Erhai camera service, `org.braun.Camera1`) into a v4l2loopback node so
//! Gaze can capture it.
//!
//! braun streams BGRA previews (bytes B, G, R, A) through a D-Bus socket;
//! v4l2loopback's `V4L2_PIX_FMT_ABGR32` has exactly that memory layout on
//! little-endian machines, so frames are passed through without conversion.
//!
//! The bridge only opens the camera while something has the loopback node
//! open (Gaze opens it per authentication attempt). It also yields to other
//! braun clients such as the Denial Camera app: braun lets the newest
//! session take the camera, and this bridge waits until braun's device is
//! idle again instead of stealing the camera back.
//!
//! Usage: gaze-bridge [--device /dev/video42] [--camera ID] [--probe]

mod proto;

use std::collections::HashMap;
use std::ffi::CString;
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsFd, AsRawFd, OwnedFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::time::{Duration, Instant};

use proto::{Reply, Request, Shared};
use zbus::zvariant::OwnedValue;

const DEFAULT_DEVICE: &str = "/dev/video42";
/// braun's previews are at most this many cells across (same as
/// `isp::PREVIEW_CELLS` in phonewave).
const PREVIEW_CELLS: u32 = 1024;

fn main() {
    if let Err(error) = run() {
        eprintln!("gaze-bridge: {error}");
        std::process::exit(1);
    }
}

struct Config {
    device: String,
    camera: Option<String>,
    probe: bool,
}

fn parse_args() -> Result<Config, String> {
    let mut config = Config {
        device: DEFAULT_DEVICE.to_string(),
        camera: None,
        probe: false,
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--device" => {
                config.device = args.next().ok_or("--device needs a path")?;
            }
            "--camera" => {
                config.camera = Some(args.next().ok_or("--camera needs an id")?);
            }
            "--probe" => config.probe = true,
            "-h" | "--help" => {
                println!("usage: gaze-bridge [--device /dev/video42] [--camera ID] [--probe]");
                std::process::exit(0);
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    Ok(config)
}

fn run() -> Result<(), String> {
    let config = parse_args()?;
    let front = front_camera()?;
    let camera_id = config.camera.clone().unwrap_or(front.id.clone());
    let preview = preview_size(front.width, front.height);
    if config.probe {
        return probe(&camera_id, preview);
    }
    eprintln!(
        "gaze-bridge: camera {camera_id} (front), preview {}x{} -> {}",
        preview.0, preview.1, config.device
    );
    serve(&config, &camera_id, preview)
}

/// The preview size braun renders for a sensor frame of `width`x`height`.
fn preview_size(width: u32, height: u32) -> (u32, u32) {
    let cells_x = (width / 2).max(1);
    let cells_y = (height / 2).max(1);
    let step = cells_x.div_ceil(PREVIEW_CELLS).max(1);
    ((cells_x / step).max(1), (cells_y / step).max(1))
}

fn probe(camera_id: &str, (width, height): (u32, u32)) -> Result<(), String> {
    let session = Session::open(camera_id)?;
    println!(
        "camera {camera_id}: sensor upright {}x{}, preview {width}x{height}",
        session.sensor_width, session.sensor_height
    );
    let mut seen = 0;
    while seen < 5 {
        match session.recv(true).map_err(|e| e.to_string())? {
            Some(Reply::Frame {
                slot,
                width,
                height,
            }) => {
                let Some(bytes) = session.frame(slot, width, height) else {
                    return Err(format!("frame outside its slot (slot {slot}, {width}x{height})"));
                };
                let mean: f64 = bytes
                    .chunks_exact(4)
                    .map(|p| (u16::from(p[0]) + u16::from(p[1]) + u16::from(p[2])) as f64 / 3.0)
                    .sum::<f64>()
                    / f64::from(width * height);
                println!("frame {seen}: {width}x{height} BGRA, mean luma {mean:.1}");
                session
                    .request(&Request::Release(slot))
                    .map_err(|e| e.to_string())?;
                seen += 1;
            }
            Some(Reply::Failed(_, text)) => return Err(format!("braun: {text}")),
            Some(_) => {}
            None => {}
        }
    }
    let _ = session.request(&Request::Close);
    Ok(())
}

// ---------------------------------------------------------------------------
// D-Bus / braun session

fn proxy() -> zbus::Result<zbus::blocking::Proxy<'static>> {
    let connection = zbus::blocking::Connection::system()?;
    zbus::blocking::Proxy::new_owned(connection, proto::NAME, proto::PATH, proto::INTERFACE)
}

struct FrontCamera {
    id: String,
    width: u32,
    height: u32,
}

fn front_camera() -> Result<FrontCamera, String> {
    let proxy = proxy().map_err(|error| format!("cannot reach braun on the system bus: {error}"))?;
    let cameras: Vec<HashMap<String, OwnedValue>> = proxy
        .get_property("Cameras")
        .map_err(|error| format!("cannot read braun cameras: {error}"))?;
    let mut fallback = None;
    for camera in cameras {
        let text = |key: &str| {
            camera
                .get(key)
                .and_then(|value| String::try_from(value.try_clone().ok()?).ok())
                .unwrap_or_default()
        };
        let number = |key: &str| {
            camera
                .get(key)
                .and_then(|value| u32::try_from(value).ok())
                .unwrap_or(0)
        };
        let found = FrontCamera {
            id: text("id"),
            width: number("width"),
            height: number("height"),
        };
        if text("facing") == "front" {
            return Ok(found);
        }
        if fallback.is_none() {
            fallback = Some(found);
        }
    }
    fallback.ok_or_else(|| "braun offers no camera".to_string())
}

struct Session {
    socket: OwnedFd,
    shared: Shared,
    slot_bytes: usize,
    sensor_width: u32,
    sensor_height: u32,
}

impl Session {
    fn connect() -> Result<OwnedFd, String> {
        let proxy = proxy().map_err(|error| format!("cannot reach braun on the system bus: {error}"))?;
        let socket: zbus::zvariant::OwnedFd = proxy
            .call("Connect", &())
            .map_err(|error| format!("cannot connect to braun: {error}"))?;
        Ok(socket.into())
    }

    /// Connects and opens `camera_id`, waiting for braun's `Opened` reply
    /// with the shared preview memory.
    fn open(camera_id: &str) -> Result<Self, String> {
        let socket = Self::connect()?;
        proto::send(socket.as_fd(), &Request::Open(camera_id.to_string()).encode(), &[])
            .map_err(|error| format!("cannot send Open: {error}"))?;
        loop {
            let Some((bytes, fds)) = proto::recv(socket.as_fd(), true)
                .map_err(|error| format!("braun session failed: {error}"))?
            else {
                continue;
            };
            let Some(reply) = Reply::decode(&bytes) else {
                continue;
            };
            match reply {
                Reply::Opened {
                    width,
                    height,
                    slots,
                    slot_bytes,
                } => {
                    let fd = fds
                        .into_iter()
                        .next()
                        .ok_or("braun opened a camera without its frames")?;
                    let slot_bytes = slot_bytes as usize;
                    let shared = Shared::open(fd, slots as usize * slot_bytes)
                        .map_err(|error| format!("cannot map braun preview memory: {error}"))?;
                    return Ok(Self {
                        socket,
                        shared,
                        slot_bytes,
                        sensor_width: width,
                        sensor_height: height,
                    });
                }
                Reply::Failed(_, text) => return Err(format!("braun: {text}")),
                _ => {}
            }
        }
    }

    fn request(&self, request: &Request) -> io::Result<()> {
        proto::send(self.socket.as_fd(), &request.encode(), &[])
    }

    fn recv(&self, wait: bool) -> io::Result<Option<Reply>> {
        let Some((bytes, _)) = proto::recv(self.socket.as_fd(), wait)? else {
            return Ok(None);
        };
        Ok(Reply::decode(&bytes))
    }

    fn frame(&self, slot: u32, width: u32, height: u32) -> Option<&[u8]> {
        let length = width as usize * height as usize * 4;
        if length > self.slot_bytes {
            return None;
        }
        self.shared.read(slot as usize * self.slot_bytes, length)
    }
}

// ---------------------------------------------------------------------------
// v4l2loopback output

const fn fourcc(a: u8, b: u8, c: u8, d: u8) -> u32 {
    u32::from_le_bytes([a, b, c, d])
}

/// `V4L2_PIX_FMT_ABGR32` ('AR24'): 32-bit BGRA, bytes B, G, R, A on
/// little-endian, which is braun's preview layout and GStreamer's BGRA.
const V4L2_PIX_FMT_ABGR32: u32 = fourcc(b'A', b'R', b'2', b'4');
const V4L2_BUF_TYPE_VIDEO_OUTPUT: u32 = 2;
const V4L2_FIELD_NONE: u32 = 1;
/// `_IOWR('V', 5, struct v4l2_format)` with a 208-byte v4l2_format
/// (asm-generic ioctl encoding, used on arm64).
const VIDIOC_S_FMT: u64 = 0xc0d05605;
/// `_IOWR('V', 28, struct v4l2_control)` (8-byte v4l2_control).
const VIDIOC_S_CTRL: u64 = 0xc008561c;
/// v4l2loopback's private `keep_format` control: with it set, a capture
/// reader may start streaming before the writer has written a frame, which
/// is what lets gaze-bridge open braun only once Gaze opens the node.
const V4L2_CID_KEEP_FORMAT: u32 = 0x0098f900;

#[repr(C)]
struct V4l2Control {
    id: u32,
    value: i32,
}

/// `struct v4l2_pix_format` from linux/videodev2.h.
#[repr(C)]
#[derive(Clone, Copy)]
struct PixFormat {
    width: u32,
    height: u32,
    pixelformat: u32,
    field: u32,
    bytesperline: u32,
    sizeimage: u32,
    colorspace: u32,
    priv_: u32,
    flags: u32,
    ycbcr_enc: u32,
    quantization: u32,
    xfer_func: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
union FormatUnion {
    pix: PixFormat,
    raw: [u8; 200],
}

/// `struct v4l2_format`: a u32 type, padding, then a 200-byte union at
/// offset 8.
#[repr(C)]
#[derive(Clone, Copy)]
struct V4l2Format {
    type_: u32,
    _pad: u32,
    fmt: FormatUnion,
}

fn pix_format(width: u32, height: u32) -> PixFormat {
    PixFormat {
        width,
        height,
        pixelformat: V4L2_PIX_FMT_ABGR32,
        field: V4L2_FIELD_NONE,
        bytesperline: width * 4,
        sizeimage: width * height * 4,
        colorspace: 0,
        priv_: 0,
        flags: 0,
        ycbcr_enc: 0,
        quantization: 0,
        xfer_func: 0,
    }
}

struct Loopback {
    file: File,
    width: u32,
    height: u32,
}

impl Loopback {
    fn open(path: &str, width: u32, height: u32) -> Result<Self, String> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_CLOEXEC)
            .open(path)
            .map_err(|error| format!("cannot open {path}: {error}"))?;
        // Gaze refuses virtual RGB nodes writable through a named ACL (the
        // seat's uaccess ACL). The service runs as root, so drop it here as
        // well as in udev; group-writable root:video 0660 is accepted.
        if let Ok(cpath) = CString::new(path) {
            // SAFETY: valid path string; a missing xattr is fine to ignore.
            unsafe {
                libc::removexattr(cpath.as_ptr(), c"system.posix_acl_access".as_ptr());
            }
        }
        let mut fmt = V4l2Format {
            type_: V4L2_BUF_TYPE_VIDEO_OUTPUT,
            _pad: 0,
            fmt: FormatUnion {
                pix: pix_format(width, height),
            },
        };
        // SAFETY: `fmt` is a u32 type, padding and a 200-byte v4l2_format
        // union, matching struct v4l2_format for VIDIOC_S_FMT.
        if unsafe { libc::ioctl(file.as_raw_fd(), VIDIOC_S_FMT as libc::c_ulong, &mut fmt) } < 0 {
            let error = io::Error::last_os_error();
            return Err(format!("VIDIOC_S_FMT on {path} failed: {error}"));
        }
        // SAFETY: VIDIOC_S_FMT filled in the pix union member.
        let actual = unsafe { fmt.fmt.pix };
        let (actual_width, actual_height, actual_format) =
            (actual.width, actual.height, actual.pixelformat);
        let keep_format = V4l2Control {
            id: V4L2_CID_KEEP_FORMAT,
            value: 1,
        };
        // SAFETY: `keep_format` is a valid 8-byte struct v4l2_control.
        if unsafe {
            libc::ioctl(
                file.as_raw_fd(),
                VIDIOC_S_CTRL as libc::c_ulong,
                &keep_format,
            )
        } < 0
        {
            let error = io::Error::last_os_error();
            return Err(format!(
                "cannot set keep_format on {path} (v4l2loopback too old?): {error}"
            ));
        }
        if actual_width != width || actual_height != height || actual_format != V4L2_PIX_FMT_ABGR32 {
            return Err(format!(
                "{path} negotiated {}x{} fourcc {:#010x}, wanted {width}x{height} ABGR32",
                actual_width, actual_height, actual_format
            ));
        }
        Ok(Self {
            file,
            width,
            height,
        })
    }

    fn write_frame(&self, bytes: &[u8]) -> io::Result<()> {
        assert_eq!(bytes.len(), self.width as usize * self.height as usize * 4);
        loop {
            // SAFETY: `bytes` is readable for its whole length.
            let written = unsafe {
                libc::write(
                    self.file.as_raw_fd(),
                    bytes.as_ptr().cast::<libc::c_void>(),
                    bytes.len(),
                )
            };
            if written >= 0 {
                if written as usize == bytes.len() {
                    return Ok(());
                }
                return Err(io::Error::other(format!(
                    "short write to v4l2loopback: {written} of {} bytes",
                    bytes.len()
                )));
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// inotify: when something opens or closes the loopback node

struct Watch {
    fd: RawFd,
    wd: i32,
}

impl Watch {
    fn open(path: &str) -> Result<Self, String> {
        // SAFETY: inotify_init1 takes only flags.
        let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if fd < 0 {
            return Err(format!("inotify_init1 failed: {}", io::Error::last_os_error()));
        }
        let cpath = CString::new(path).map_err(|_| format!("invalid path {path:?}"))?;
        // SAFETY: `cpath` is a valid C string.
        let wd = unsafe {
            libc::inotify_add_watch(
                fd,
                cpath.as_ptr(),
                libc::IN_OPEN | libc::IN_CLOSE | libc::IN_CLOSE_WRITE | libc::IN_CLOSE_NOWRITE,
            )
        };
        if wd < 0 {
            let error = io::Error::last_os_error();
            // SAFETY: fd was created above.
            unsafe { libc::close(fd) };
            return Err(format!("cannot watch {path}: {error}"));
        }
        Ok(Self { fd, wd })
    }

    fn raw_fd(&self) -> RawFd {
        self.fd
    }

    /// Drains pending events and updates the count of open handles on the
    /// device node. Returns an error if the watch was removed (for example
    /// the node was recreated), so the service can restart.
    fn drain(&self, readers: &mut u32) -> Result<(), String> {
        let mut buffer = [0u8; 4096];
        loop {
            // SAFETY: reads into `buffer`.
            let length = unsafe {
                libc::read(self.fd, buffer.as_mut_ptr().cast::<libc::c_void>(), buffer.len())
            };
            if length < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::WouldBlock {
                    return Ok(());
                }
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(format!("inotify read failed: {error}"));
            }
            if length == 0 {
                return Ok(());
            }
            let length = length as usize;
            let mut offset = 0;
            while offset + 16 <= length {
                let wd = i32::from_ne_bytes(buffer[offset..offset + 4].try_into().unwrap());
                let mask = u32::from_ne_bytes(buffer[offset + 4..offset + 8].try_into().unwrap());
                let name_len =
                    u32::from_ne_bytes(buffer[offset + 12..offset + 16].try_into().unwrap());
                offset += 16 + name_len as usize;
                if wd == self.wd {
                    if mask & libc::IN_IGNORED != 0 {
                        return Err("device watch removed (node recreated?)".to_string());
                    }
                    if mask & libc::IN_Q_OVERFLOW != 0 {
                        *readers = 0;
                    } else if mask & libc::IN_OPEN != 0 {
                        *readers = readers.saturating_add(1);
                    } else if mask & libc::IN_CLOSE != 0 {
                        *readers = readers.saturating_sub(1);
                    }
                }
            }
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        // SAFETY: fd was created by inotify_init1 and is owned here.
        unsafe { libc::close(self.fd) };
    }
}

fn poll_fds(fds: &[RawFd], timeout_ms: i32) -> Result<Vec<bool>, String> {
    let mut pollfds: Vec<libc::pollfd> = fds
        .iter()
        .map(|&fd| libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        })
        .collect();
    loop {
        // SAFETY: `pollfds` is a valid array for its length.
        let result = unsafe {
            libc::poll(
                pollfds.as_mut_ptr(),
                pollfds.len() as libc::nfds_t,
                timeout_ms,
            )
        };
        if result >= 0 {
            return Ok(pollfds.iter().map(|p| p.revents != 0).collect());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(format!("poll failed: {error}"));
        }
    }
}

/// True while braun has a camera's `/dev/video*` capture node open, i.e.
/// some client (the Denial Camera app) is streaming it.
fn braun_busy() -> bool {
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_str().and_then(|s| s.parse::<u32>().ok()).is_none() {
            continue;
        }
        let comm = std::fs::read_to_string(entry.path().join("comm")).unwrap_or_default();
        if comm.trim() != "braun" {
            continue;
        }
        let Ok(fds) = std::fs::read_dir(entry.path().join("fd")) else {
            continue;
        };
        for fd in fds.flatten() {
            if let Ok(target) = std::fs::read_link(fd.path())
                && target.to_string_lossy().starts_with("/dev/video")
            {
                return true;
            }
        }
    }
    false
}

// ---------------------------------------------------------------------------
// Relay loop

enum Pump {
    /// No more messages right now; the session is still alive.
    Active,
    /// braun closed the camera (another app took it, or a device error).
    Closed(String),
    /// The session socket failed or closed.
    Gone(String),
}

fn pump(session: &Session, loopback: &Loopback) -> Pump {
    loop {
        match session.recv(false) {
            Ok(Some(Reply::Frame {
                slot,
                width,
                height,
            })) => {
                if let Some(bytes) = session.frame(slot, width, height) {
                    if width == loopback.width && height == loopback.height {
                        if let Err(error) = loopback.write_frame(bytes) {
                            eprintln!("gaze-bridge: writing frame failed: {error}");
                        }
                    } else {
                        eprintln!(
                            "gaze-bridge: frame {width}x{height} does not match loopback {}x{}",
                            loopback.width, loopback.height
                        );
                    }
                }
                let _ = session.request(&Request::Release(slot));
            }
            Ok(Some(Reply::Failed(0, text))) => return Pump::Closed(text),
            Ok(Some(Reply::Failed(shot, text))) => {
                eprintln!("gaze-bridge: braun photo {shot} failed: {text}");
            }
            Ok(Some(_)) => continue,
            Ok(None) => return Pump::Active,
            Err(error) => return Pump::Gone(error.to_string()),
        }
    }
}

fn serve(config: &Config, camera_id: &str, (width, height): (u32, u32)) -> Result<(), String> {
    let loopback = Loopback::open(&config.device, width, height)?;
    let watch = Watch::open(&config.device)?;
    let mut readers: u32 = 0;
    let mut session: Option<Session> = None;
    let mut retry_at = Instant::now();

    loop {
        watch.drain(&mut readers)?;

        if session.is_none() {
            if readers > 0 && Instant::now() >= retry_at && !braun_busy() {
                match Session::open(camera_id) {
                    Ok(opened) => {
                        eprintln!(
                            "gaze-bridge: opened {camera_id} for {readers} reader(s)"
                        );
                        session = Some(opened);
                    }
                    Err(error) => {
                        eprintln!("gaze-bridge: cannot open {camera_id}: {error}");
                        retry_at = Instant::now() + Duration::from_millis(500);
                    }
                }
            }
            if session.is_none() {
                poll_fds(&[watch.raw_fd()], 100)?;
                continue;
            }
        }

        if readers == 0 {
            if let Some(active) = session.take() {
                let _ = active.request(&Request::Close);
                eprintln!("gaze-bridge: no reader, closed {camera_id}");
            }
            retry_at = Instant::now();
            continue;
        }

        let socket = session.as_ref().unwrap().socket.as_raw_fd();
        let ready = poll_fds(&[watch.raw_fd(), socket], 100)?;
        if ready[0] {
            watch.drain(&mut readers)?;
        }
        if readers == 0 || !ready[1] {
            continue;
        }
        let outcome = pump(session.as_ref().unwrap(), &loopback);
        match outcome {
            Pump::Active => {}
            Pump::Closed(text) => {
                eprintln!("gaze-bridge: braun closed {camera_id}: {text}");
                session = None;
                // Let braun's session drop the device, then wait (in the idle
                // branch) until any other client has finished with it.
                retry_at = Instant::now() + Duration::from_millis(250);
            }
            Pump::Gone(text) => {
                eprintln!("gaze-bridge: braun session ended: {text}");
                session = None;
                retry_at = Instant::now() + Duration::from_millis(500);
            }
        }
    }
}
