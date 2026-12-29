#[cfg(feature = "libc")]
use std::os::unix::prelude::AsRawFd;
#[cfg(feature = "bracketed-paste")]
use std::time::Instant;
use std::{collections::VecDeque, io, os::unix::net::UnixStream, time::Duration};

#[cfg(not(feature = "libc"))]
use rustix::fd::{AsFd, AsRawFd};

use signal_hook::low_level::pipe;

use crate::event::timeout::PollTimeout;
use crate::event::Event;
use filedescriptor::{poll, pollfd, POLLIN};

#[cfg(feature = "event-stream")]
use crate::event::sys::Waker;
use crate::event::{source::EventSource, sys::unix::parse::parse_event, InternalEvent};
#[cfg(feature = "bracketed-paste")]
use crate::event::{KeyCode, KeyEvent, KeyModifiers};
use crate::terminal::sys::file_descriptor::{tty_fd, FileDesc};

/// Holds a prototypical Waker and a receiver we can wait on when doing select().
#[cfg(feature = "event-stream")]
struct WakePipe {
    receiver: UnixStream,
    waker: Waker,
}

#[cfg(feature = "event-stream")]
impl WakePipe {
    fn new() -> io::Result<Self> {
        let (receiver, sender) = nonblocking_unix_pair()?;
        Ok(WakePipe {
            receiver,
            waker: Waker::new(sender),
        })
    }
}

// I (@zrzka) wasn't able to read more than 1_022 bytes when testing
// reading on macOS/Linux -> we don't need bigger buffer and 1k of bytes
// is enough.
const TTY_BUFFER_SIZE: usize = 1_024;
#[cfg(feature = "bracketed-paste")]
const PASTE_IDLE_WAIT: Duration = Duration::from_secs(3);
#[cfg(feature = "bracketed-paste")]
const PASTE_START: &[u8] = b"\x1B[200~";
#[cfg(feature = "bracketed-paste")]
const PASTE_END: &[u8] = b"\x1B[201~";
#[cfg(feature = "bracketed-paste")]
const CTRL_C_KITTY: &[u8] = b"\x1B[99;5u";
#[cfg(feature = "bracketed-paste")]
const CTRL_C_KITTY_PRESS: &[u8] = b"\x1B[99;5:1u";
#[cfg(feature = "bracketed-paste")]
const CTRL_C_MODIFY_OTHER_KEYS: &[u8] = b"\x1B[27;5;99~";

#[cfg(feature = "bracketed-paste")]
fn ctrl_c_escape_suffix(body: &[u8]) -> Option<&'static [u8]> {
    for seq in [CTRL_C_KITTY, CTRL_C_KITTY_PRESS, CTRL_C_MODIFY_OTHER_KEYS] {
        if body.ends_with(seq) {
            return Some(seq);
        }
    }
    None
}

pub(crate) struct UnixInternalEventSource {
    parser: Parser,
    tty_buffer: [u8; TTY_BUFFER_SIZE],
    tty: FileDesc<'static>,
    winch_signal_receiver: UnixStream,
    #[cfg(feature = "event-stream")]
    wake_pipe: WakePipe,
}

fn nonblocking_unix_pair() -> io::Result<(UnixStream, UnixStream)> {
    let (receiver, sender) = UnixStream::pair()?;
    receiver.set_nonblocking(true)?;
    sender.set_nonblocking(true)?;
    Ok((receiver, sender))
}

impl UnixInternalEventSource {
    pub fn new() -> io::Result<Self> {
        UnixInternalEventSource::from_file_descriptor(tty_fd()?)
    }

    pub(crate) fn from_file_descriptor(input_fd: FileDesc<'static>) -> io::Result<Self> {
        Ok(UnixInternalEventSource {
            parser: Parser::default(),
            tty_buffer: [0u8; TTY_BUFFER_SIZE],
            tty: input_fd,
            winch_signal_receiver: {
                let (receiver, sender) = nonblocking_unix_pair()?;
                // Unregistering is unnecessary because EventSource is a singleton
                #[cfg(feature = "libc")]
                pipe::register(libc::SIGWINCH, sender)?;
                #[cfg(not(feature = "libc"))]
                pipe::register(rustix::process::Signal::WINCH.as_raw(), sender)?;
                receiver
            },
            #[cfg(feature = "event-stream")]
            wake_pipe: WakePipe::new()?,
        })
    }
}

/// read_complete reads from a non-blocking file descriptor
/// until the buffer is full or it would block.
///
/// Similar to `std::io::Read::read_to_end`, except this function
/// only fills the given buffer and does not read beyond that.
fn read_complete(fd: &FileDesc, buf: &mut [u8]) -> io::Result<usize> {
    loop {
        match fd.read(buf) {
            Ok(x) => return Ok(x),
            Err(e) => match e.kind() {
                io::ErrorKind::WouldBlock => return Ok(0),
                io::ErrorKind::Interrupted => continue,
                _ => return Err(e),
            },
        }
    }
}

impl EventSource for UnixInternalEventSource {
    fn try_read(&mut self, timeout: Option<Duration>) -> io::Result<Option<InternalEvent>> {
        let timeout = PollTimeout::new(timeout);

        fn make_pollfd<F: AsRawFd>(fd: &F) -> pollfd {
            pollfd {
                fd: fd.as_raw_fd(),
                events: POLLIN,
                revents: 0,
            }
        }

        #[cfg(not(feature = "event-stream"))]
        let mut fds = [
            make_pollfd(&self.tty),
            make_pollfd(&self.winch_signal_receiver),
        ];

        #[cfg(feature = "event-stream")]
        let mut fds = [
            make_pollfd(&self.tty),
            make_pollfd(&self.winch_signal_receiver),
            make_pollfd(&self.wake_pipe.receiver),
        ];

        if let Some(event) = self.parser.next() {
            return Ok(Some(event));
        }
        if self.parser.paste_idle_wait() == Some(Duration::ZERO) {
            self.parser.flush_unterminated_paste();
            if let Some(event) = self.parser.next() {
                return Ok(Some(event));
            }
        }

        while timeout.leftover().map_or(true, |t| !t.is_zero()) {
            // check if there are buffered events from the last read
            if let Some(event) = self.parser.next() {
                return Ok(Some(event));
            }
            let wait = match (self.parser.paste_idle_wait(), timeout.leftover()) {
                (Some(paste), Some(left)) => Some(paste.min(left)),
                (paste, left) => paste.or(left),
            };
            match poll(&mut fds, wait) {
                Err(filedescriptor::Error::Poll(e)) | Err(filedescriptor::Error::Io(e)) => {
                    match e.kind() {
                        // retry on EINTR
                        io::ErrorKind::Interrupted => continue,
                        _ => return Err(e),
                    }
                }
                Err(e) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Other,
                        format!("got unexpected error while polling: {:?}", e),
                    ))
                }
                Ok(_) => (),
            };
            if fds[0].revents & POLLIN != 0 {
                loop {
                    let read_count = read_complete(&self.tty, &mut self.tty_buffer)?;
                    if read_count > 0 {
                        self.parser.advance(
                            &self.tty_buffer[..read_count],
                            read_count == TTY_BUFFER_SIZE,
                        );
                    }

                    if let Some(event) = self.parser.next() {
                        return Ok(Some(event));
                    }

                    if read_count == 0 {
                        break;
                    }
                }
            } else if self.parser.paste_idle_wait() == Some(Duration::ZERO) {
                self.parser.flush_unterminated_paste();
                if let Some(event) = self.parser.next() {
                    return Ok(Some(event));
                }
            }
            if fds[1].revents & POLLIN != 0 {
                #[cfg(feature = "libc")]
                let fd = FileDesc::new(self.winch_signal_receiver.as_raw_fd(), false);
                #[cfg(not(feature = "libc"))]
                let fd = FileDesc::Borrowed(self.winch_signal_receiver.as_fd());
                // drain the pipe
                while read_complete(&fd, &mut [0; 1024])? != 0 {}
                // TODO Should we remove tput?
                //
                // This can take a really long time, because terminal::size can
                // launch new process (tput) and then it parses its output. It's
                // not a really long time from the absolute time point of view, but
                // it's a really long time from the mio, async-std/tokio executor, ...
                // point of view.
                let new_size = crate::terminal::size()?;
                return Ok(Some(InternalEvent::Event(Event::Resize(
                    new_size.0, new_size.1,
                ))));
            }

            #[cfg(feature = "event-stream")]
            if fds[2].revents & POLLIN != 0 {
                #[cfg(feature = "libc")]
                let fd = FileDesc::new(self.wake_pipe.receiver.as_raw_fd(), false);
                #[cfg(not(feature = "libc"))]
                let fd = FileDesc::Borrowed(self.wake_pipe.receiver.as_fd());
                // drain the pipe
                while read_complete(&fd, &mut [0; 1024])? != 0 {}

                return Err(std::io::Error::new(
                    std::io::ErrorKind::Interrupted,
                    "Poll operation was woken up by `Waker::wake`",
                ));
            }
        }
        Ok(None)
    }

    #[cfg(feature = "event-stream")]
    fn waker(&self) -> Waker {
        self.wake_pipe.waker.clone()
    }
}

//
// Following `Parser` structure exists for two reasons:
//
//  * mimic anes Parser interface
//  * move the advancing, parsing, ... stuff out of the `try_read` method
//
#[derive(Debug)]
struct Parser {
    buffer: Vec<u8>,
    internal_events: VecDeque<InternalEvent>,
    #[cfg(feature = "bracketed-paste")]
    paste_last_byte: Option<Instant>,
    #[cfg(feature = "bracketed-paste")]
    after_paste_timeout: bool,
    #[cfg(feature = "bracketed-paste")]
    reentered_paste: bool,
}

impl Default for Parser {
    fn default() -> Self {
        Parser {
            // This buffer is used for -> 1 <- ANSI escape sequence. Are we
            // aware of any ANSI escape sequence that is bigger? Can we make
            // it smaller?
            //
            // Probably not worth spending more time on this as "there's a plan"
            // to use the anes crate parser.
            buffer: Vec::with_capacity(256),
            // TTY_BUFFER_SIZE is 1_024 bytes. How many ANSI escape sequences can
            // fit? What is an average sequence length? Let's guess here
            // and say that the average ANSI escape sequence length is 8 bytes. Thus
            // the buffer size should be 1024/8=128 to avoid additional allocations
            // when processing large amounts of data.
            //
            // There's no need to make it bigger, because when you look at the `try_read`
            // method implementation, all events are consumed before the next TTY_BUFFER
            // is processed -> events pushed.
            internal_events: VecDeque::with_capacity(128),
            #[cfg(feature = "bracketed-paste")]
            paste_last_byte: None,
            #[cfg(feature = "bracketed-paste")]
            after_paste_timeout: false,
            #[cfg(feature = "bracketed-paste")]
            reentered_paste: false,
        }
    }
}

impl Parser {
    fn advance(&mut self, buffer: &[u8], more: bool) {
        #[cfg(feature = "bracketed-paste")]
        self.reenter_paste_if_chunk(buffer, more);
        for (idx, byte) in buffer.iter().enumerate() {
            let more = idx + 1 < buffer.len() || more;

            self.buffer.push(*byte);
            #[cfg(feature = "bracketed-paste")]
            if self.handle_open_paste_byte(*byte) {
                continue;
            }

            match parse_event(&self.buffer, more) {
                Ok(Some(ie)) => {
                    #[cfg(feature = "bracketed-paste")]
                    let drop_empty = self.reentered_paste
                        && matches!(&ie, InternalEvent::Event(Event::Paste(s)) if s.is_empty());
                    #[cfg(feature = "bracketed-paste")]
                    {
                        self.reentered_paste = false;
                        self.after_paste_timeout = false;
                        self.paste_last_byte = None;
                    }
                    #[cfg(feature = "bracketed-paste")]
                    if !drop_empty {
                        self.internal_events.push_back(ie);
                    }
                    #[cfg(not(feature = "bracketed-paste"))]
                    self.internal_events.push_back(ie);
                    self.buffer.clear();
                }
                Ok(None) => {
                    // Event can't be parsed, because we don't have enough bytes for
                    // the current sequence. Keep the buffer and process next bytes.
                }
                Err(_) => {
                    // Event can't be parsed (not enough parameters, parameter is not a number, ...).
                    // Clear the buffer and continue with another sequence.
                    self.buffer.clear();
                    #[cfg(feature = "bracketed-paste")]
                    {
                        self.paste_last_byte = None;
                        self.reentered_paste = false;
                    }
                }
            }
        }
        #[cfg(feature = "bracketed-paste")]
        {
            if self.buffer.starts_with(PASTE_START) {
                self.paste_last_byte = Some(Instant::now());
                self.after_paste_timeout = false;
            } else {
                self.paste_last_byte = None;
            }
        }
    }

    #[cfg(feature = "bracketed-paste")]
    fn reenter_paste_if_chunk(&mut self, buffer: &[u8], more: bool) {
        if !self.after_paste_timeout || !self.buffer.is_empty() || buffer.is_empty() {
            return;
        }
        if buffer.starts_with(PASTE_START) {
            self.after_paste_timeout = false;
            return;
        }
        if Self::is_single_manual_keystroke(buffer, more) {
            if buffer != b"\x1B" {
                self.after_paste_timeout = false;
            }
            return;
        }
        self.after_paste_timeout = false;
        self.reentered_paste = true;
        self.buffer.extend_from_slice(PASTE_START);
    }

    #[cfg(feature = "bracketed-paste")]
    fn is_single_manual_keystroke(buffer: &[u8], more: bool) -> bool {
        if more || buffer.is_empty() || buffer.contains(&b'\n') {
            return false;
        }
        if buffer.len() == 1 {
            return true;
        }
        if buffer == PASTE_START
            || buffer == PASTE_END
            || PASTE_END.starts_with(buffer)
            || PASTE_START.starts_with(buffer)
        {
            return false;
        }
        if let Ok(text) = std::str::from_utf8(buffer) {
            if text.chars().count() == 1 {
                return true;
            }
        }
        if buffer[0] == 0x1B
            && !buffer[1..].contains(&0x1B)
            && !buffer.contains(&b'\r')
            && !buffer.contains(&0x03)
        {
            if let Ok(Some(InternalEvent::Event(Event::Key(_)))) = parse_event(buffer, false) {
                return true;
            }
        }
        false
    }

    #[cfg(feature = "bracketed-paste")]
    fn handle_open_paste_byte(&mut self, byte: u8) -> bool {
        if self.buffer.len() <= PASTE_START.len() || !self.buffer.starts_with(PASTE_START) {
            return false;
        }
        if byte == 0x03 {
            let body_end = self.buffer.len() - 1;
            self.emit_paste_body(body_end);
            self.emit_ctrl_c();
            self.buffer.clear();
            self.paste_last_byte = None;
            self.reentered_paste = false;
            return true;
        }
        if let Some(seq) = ctrl_c_escape_suffix(&self.buffer[PASTE_START.len()..]) {
            let body_end = self.buffer.len() - seq.len();
            self.emit_paste_body(body_end);
            self.emit_ctrl_c();
            self.buffer.clear();
            self.paste_last_byte = None;
            self.reentered_paste = false;
            return true;
        }
        if self.buffer[PASTE_START.len()..].ends_with(PASTE_START) {
            let body_end = self.buffer.len() - PASTE_START.len();
            self.emit_paste_body(body_end);
            self.buffer.truncate(PASTE_START.len());
            self.reentered_paste = false;
            return true;
        }
        false
    }

    #[cfg(feature = "bracketed-paste")]
    fn emit_paste_body(&mut self, body_end: usize) {
        if body_end > PASTE_START.len() {
            let paste =
                String::from_utf8_lossy(&self.buffer[PASTE_START.len()..body_end]).into_owned();
            self.internal_events
                .push_back(InternalEvent::Event(Event::Paste(paste)));
        }
    }

    #[cfg(feature = "bracketed-paste")]
    fn emit_ctrl_c(&mut self) {
        self.internal_events
            .push_back(InternalEvent::Event(Event::Key(KeyEvent::new(
                KeyCode::Char('c'),
                KeyModifiers::CONTROL,
            ))));
    }

    #[cfg(feature = "bracketed-paste")]
    fn paste_idle_wait(&self) -> Option<Duration> {
        self.paste_last_byte
            .map(|since| PASTE_IDLE_WAIT.saturating_sub(since.elapsed()))
    }

    #[cfg(not(feature = "bracketed-paste"))]
    fn paste_idle_wait(&self) -> Option<Duration> {
        None
    }

    #[cfg(feature = "bracketed-paste")]
    fn flush_unterminated_paste(&mut self) {
        if self.paste_last_byte.take().is_none() {
            return;
        }
        if self.buffer.starts_with(PASTE_START) {
            self.emit_paste_body(self.buffer.len());
            self.buffer.clear();
            self.after_paste_timeout = true;
            self.reentered_paste = false;
        }
    }

    #[cfg(not(feature = "bracketed-paste"))]
    fn flush_unterminated_paste(&mut self) {}
}

impl Iterator for Parser {
    type Item = InternalEvent;

    fn next(&mut self) -> Option<Self::Item> {
        self.internal_events.pop_front()
    }
}
