use std::{
    collections::VecDeque,
    io,
    time::{Duration, Instant},
};

use mio::{unix::SourceFd, Events, Interest, Poll, Token};
use signal_hook_mio::v1_0::Signals;

#[cfg(feature = "event-stream")]
use crate::event::sys::Waker;
use crate::event::{
    source::EventSource, sys::unix::parse::parse_event, timeout::PollTimeout, Event, InternalEvent,
    KeyCode,
};
#[cfg(feature = "bracketed-paste")]
use crate::event::{KeyEvent, KeyModifiers};
use crate::terminal::sys::file_descriptor::{tty_fd, FileDesc};

// Tokens to identify file descriptor
const TTY_TOKEN: Token = Token(0);
const SIGNAL_TOKEN: Token = Token(1);
#[cfg(feature = "event-stream")]
const WAKE_TOKEN: Token = Token(2);

// I (@zrzka) wasn't able to read more than 1_022 bytes when testing
// reading on macOS/Linux -> we don't need bigger buffer and 1k of bytes
// is enough.
const TTY_BUFFER_SIZE: usize = 1_024;

const LONE_ESC_WAIT: Duration = Duration::from_millis(100);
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
    poll: Poll,
    events: Events,
    parser: Parser,
    tty_buffer: [u8; TTY_BUFFER_SIZE],
    tty_fd: FileDesc<'static>,
    signals: Signals,
    #[cfg(feature = "event-stream")]
    waker: Waker,
}

impl UnixInternalEventSource {
    pub fn new() -> io::Result<Self> {
        UnixInternalEventSource::from_file_descriptor(tty_fd()?)
    }

    pub(crate) fn from_file_descriptor(input_fd: FileDesc<'static>) -> io::Result<Self> {
        let poll = Poll::new()?;
        let registry = poll.registry();

        let tty_raw_fd = input_fd.raw_fd();
        let mut tty_ev = SourceFd(&tty_raw_fd);
        registry.register(&mut tty_ev, TTY_TOKEN, Interest::READABLE)?;

        let mut signals = Signals::new([signal_hook::consts::SIGWINCH])?;
        registry.register(&mut signals, SIGNAL_TOKEN, Interest::READABLE)?;

        #[cfg(feature = "event-stream")]
        let waker = Waker::new(registry, WAKE_TOKEN)?;

        Ok(UnixInternalEventSource {
            poll,
            events: Events::with_capacity(3),
            parser: Parser::default(),
            tty_buffer: [0u8; TTY_BUFFER_SIZE],
            tty_fd: input_fd,
            signals,
            #[cfg(feature = "event-stream")]
            waker,
        })
    }

    fn input_waiting(&self) -> bool {
        matches!(rustix::io::ioctl_fionread(&self.tty_fd), Ok(count) if count > 0)
    }

    fn expire_held_esc(&mut self) -> Option<InternalEvent> {
        if self.parser.lone_esc_wait()? > Duration::ZERO {
            return None;
        }
        if self.input_waiting() {
            if let Ok(read_count @ 1..) = self.tty_fd.read(&mut self.tty_buffer) {
                self.parser.advance(
                    &self.tty_buffer[..read_count],
                    read_count == TTY_BUFFER_SIZE,
                );
                return self.parser.next();
            }
        }
        self.parser.flush_lone_esc()
    }
    fn expire_pending(&mut self) -> Option<InternalEvent> {
        if let Some(event) = self.expire_held_esc() {
            return Some(event);
        }
        self.expire_unterminated_paste()
    }

    #[cfg(feature = "bracketed-paste")]
    fn expire_unterminated_paste(&mut self) -> Option<InternalEvent> {
        if self.parser.paste_idle_wait()? > Duration::ZERO {
            return None;
        }
        if self.input_waiting() {
            if let Ok(read_count @ 1..) = self.tty_fd.read(&mut self.tty_buffer) {
                self.parser.advance(
                    &self.tty_buffer[..read_count],
                    read_count == TTY_BUFFER_SIZE,
                );
                return self.parser.next();
            }
        }
        self.parser.flush_unterminated_paste();
        self.parser.next()
    }

    #[cfg(not(feature = "bracketed-paste"))]
    fn expire_unterminated_paste(&mut self) -> Option<InternalEvent> {
        None
    }
}

impl EventSource for UnixInternalEventSource {
    fn try_read(&mut self, timeout: Option<Duration>) -> io::Result<Option<InternalEvent>> {
        if let Some(event) = self.parser.next() {
            return Ok(Some(event));
        }
        if let Some(event) = self.expire_pending() {
            return Ok(Some(event));
        }

        let timeout = PollTimeout::new(timeout);

        loop {
            let wait = match (self.parser.pending_wait(), timeout.leftover()) {
                (Some(pending), Some(left)) => Some(pending.min(left)),
                (pending, left) => pending.or(left),
            };
            if let Err(e) = self.poll.poll(&mut self.events, wait) {
                // Mio will throw an interrupted error in case of cursor position retrieval. We need to retry until it succeeds.
                // Previous versions of Mio (< 0.7) would automatically retry the poll call if it was interrupted (if EINTR was returned).
                // https://docs.rs/mio/0.7.0/mio/struct.Poll.html#notes
                if e.kind() == io::ErrorKind::Interrupted {
                    continue;
                } else {
                    return Err(e);
                }
            };

            if self.events.is_empty() {
                if let Some(event) = self.expire_pending() {
                    return Ok(Some(event));
                }
                if timeout.elapsed() {
                    return Ok(None);
                }
                continue;
            }

            for token in self.events.iter().map(|x| x.token()) {
                match token {
                    TTY_TOKEN => {
                        loop {
                            match self.tty_fd.read(&mut self.tty_buffer) {
                                Ok(0) => {
                                    self.parser.flush_held_esc();
                                    self.parser.flush_unterminated_paste();
                                    if let Some(event) = self.parser.next() {
                                        return Ok(Some(event));
                                    }
                                    break;
                                }
                                Ok(read_count) => {
                                    let more =
                                        read_count == TTY_BUFFER_SIZE || self.input_waiting();
                                    self.parser.advance(&self.tty_buffer[..read_count], more);
                                }
                                Err(e) => {
                                    // No more data to read at the moment. We will receive another event
                                    if e.kind() == io::ErrorKind::WouldBlock {
                                        break;
                                    }
                                    // once more data is available to read.
                                    else if e.kind() == io::ErrorKind::Interrupted {
                                        continue;
                                    }
                                }
                            };

                            if let Some(event) = self.parser.next() {
                                return Ok(Some(event));
                            }
                            if self.parser.pending_wait().is_some() && !self.input_waiting() {
                                break;
                            }
                        }
                    }
                    SIGNAL_TOKEN => {
                        if self.signals.pending().next() == Some(signal_hook::consts::SIGWINCH) {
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
                    }
                    #[cfg(feature = "event-stream")]
                    WAKE_TOKEN => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::Interrupted,
                            "Poll operation was woken up by `Waker::wake`",
                        ));
                    }
                    _ => unreachable!("Synchronize Evented handle registration & token handling"),
                }
            }

            // Processing above can take some time, check if timeout expired
            if timeout.elapsed() {
                return Ok(None);
            }
        }
    }

    fn release_held_escape(&mut self) -> bool {
        self.parser.flush_held_esc()
    }

    #[cfg(feature = "event-stream")]
    fn waker(&self) -> Waker {
        self.waker.clone()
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
    lone_esc_since: Option<Instant>,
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
            lone_esc_since: None,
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
        if self.lone_esc_since.take().is_some() && !matches!(buffer.first(), Some(b'[' | b'O')) {
            self.flush_esc();
        }
        #[cfg(feature = "bracketed-paste")]
        self.reenter_paste_if_chunk(buffer, more);
        for (idx, byte) in buffer.iter().enumerate() {
            self.buffer.push(*byte);
            #[cfg(feature = "bracketed-paste")]
            if self.handle_open_paste_byte(*byte) {
                continue;
            }
            let more = idx + 1 < buffer.len() || more || self.buffer == b"\x1B";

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
        if self.buffer == b"\x1B" {
            self.lone_esc_since = Some(Instant::now());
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

    fn pending_wait(&self) -> Option<Duration> {
        match (self.lone_esc_wait(), self.paste_idle_wait()) {
            (Some(esc), Some(paste)) => Some(esc.min(paste)),
            (esc, paste) => esc.or(paste),
        }
    }

    fn lone_esc_wait(&self) -> Option<Duration> {
        self.lone_esc_since
            .map(|since| LONE_ESC_WAIT.saturating_sub(since.elapsed()))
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

    fn flush_lone_esc(&mut self) -> Option<InternalEvent> {
        if self.lone_esc_wait()? > Duration::ZERO {
            return None;
        }
        self.flush_held_esc();
        self.internal_events.pop_front()
    }

    fn flush_held_esc(&mut self) -> bool {
        let held = self.lone_esc_since.take().is_some();
        if held {
            self.flush_esc();
        }
        held
    }

    fn flush_esc(&mut self) {
        self.buffer.clear();
        #[cfg(feature = "bracketed-paste")]
        {
            self.after_paste_timeout = false;
        }
        self.internal_events
            .push_back(InternalEvent::Event(Event::Key(KeyCode::Esc.into())));
    }
}

impl Iterator for Parser {
    type Item = InternalEvent;

    fn next(&mut self) -> Option<Self::Item> {
        self.internal_events.pop_front()
    }
}

#[cfg(test)]
mod tests {
    use std::{
        io::Write,
        os::unix::net::UnixStream,
        time::{Duration, Instant},
    };

    use super::{Parser, UnixInternalEventSource, LONE_ESC_WAIT};
    use crate::event::{
        source::EventSource, Event, InternalEvent, KeyCode, KeyEvent, KeyModifiers,
    };
    use crate::terminal::sys::file_descriptor::FileDesc;

    fn key(code: KeyCode, modifiers: KeyModifiers) -> InternalEvent {
        InternalEvent::Event(Event::Key(KeyEvent::new(code, modifiers)))
    }

    fn plain(code: KeyCode) -> InternalEvent {
        key(code, KeyModifiers::NONE)
    }

    fn after_lone_esc(chunk: &[u8]) -> Vec<InternalEvent> {
        let mut parser = Parser::default();
        parser.advance(b"\x1B", false);
        assert_eq!(parser.next(), None);
        parser.advance(chunk, false);
        parser.collect()
    }

    #[test]
    fn a_held_esc_joins_a_csi_or_ss3_sequence_that_follows_in_time() {
        assert_eq!(after_lone_esc(b"[A"), [plain(KeyCode::Up)]);
        assert_eq!(after_lone_esc(b"OA"), [plain(KeyCode::Up)]);
    }

    #[test]
    fn a_held_esc_is_esc_before_any_other_byte() {
        assert_eq!(
            after_lone_esc(b"\r"),
            [plain(KeyCode::Esc), plain(KeyCode::Enter)]
        );
        assert_eq!(
            after_lone_esc(b"y"),
            [plain(KeyCode::Esc), plain(KeyCode::Char('y'))]
        );
        assert_eq!(
            after_lone_esc(b"\x7F"),
            [plain(KeyCode::Esc), plain(KeyCode::Backspace)]
        );
        assert_eq!(
            after_lone_esc(b"\x1B[A"),
            [plain(KeyCode::Esc), plain(KeyCode::Up)]
        );
    }

    #[test]
    fn a_held_esc_past_its_wait_is_flushed_without_more_input() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B", false);
        assert_eq!(parser.flush_lone_esc(), None);
        parser.lone_esc_since = Instant::now().checked_sub(LONE_ESC_WAIT);
        assert_eq!(parser.flush_lone_esc(), Some(plain(KeyCode::Esc)));
        assert_eq!(parser.lone_esc_wait(), None);
        parser.advance(b"[A", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [
                plain(KeyCode::Char('[')),
                key(KeyCode::Char('A'), KeyModifiers::SHIFT)
            ]
        );
    }

    #[test]
    fn esc_and_a_letter_in_one_read_stay_alt_with_that_letter() {
        let mut parser = Parser::default();
        parser.advance(b"\x1Bb", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [key(KeyCode::Char('b'), KeyModifiers::ALT)]
        );
    }

    fn source_with_peer() -> (UnixInternalEventSource, UnixStream) {
        let (ours, peer) = UnixStream::pair().unwrap();
        let source =
            UnixInternalEventSource::from_file_descriptor(FileDesc::Owned(ours.into())).unwrap();
        (source, peer)
    }

    fn hold_esc(source: &mut UnixInternalEventSource, peer: &mut UnixStream) {
        peer.write_all(b"\x1B").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.lone_esc_wait().is_some());
    }

    fn expire(source: &mut UnixInternalEventSource) {
        source.parser.lone_esc_since = Instant::now().checked_sub(LONE_ESC_WAIT);
    }

    fn next(source: &mut UnixInternalEventSource) -> Option<InternalEvent> {
        source.try_read(Some(Duration::from_millis(200))).unwrap()
    }

    fn bracket_then_shift_a() -> [Option<InternalEvent>; 2] {
        [
            Some(plain(KeyCode::Char('['))),
            Some(key(KeyCode::Char('A'), KeyModifiers::SHIFT)),
        ]
    }

    #[test]
    fn a_held_esc_past_its_wait_joins_a_sequence_that_already_arrived() {
        let (mut source, mut peer) = source_with_peer();
        hold_esc(&mut source, &mut peer);
        peer.write_all(b"[A").unwrap();
        expire(&mut source);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(plain(KeyCode::Up))
        );
    }

    #[test]
    fn a_held_esc_past_its_wait_with_nothing_arrived_is_esc_and_joins_nothing_later() {
        let (mut source, mut peer) = source_with_peer();
        hold_esc(&mut source, &mut peer);
        expire(&mut source);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(plain(KeyCode::Esc))
        );
        peer.write_all(b"[A").unwrap();
        assert_eq!(
            [next(&mut source), next(&mut source)],
            bracket_then_shift_a()
        );
    }

    #[test]
    fn a_held_esc_released_before_a_pause_never_joins_what_follows() {
        let (mut source, mut peer) = source_with_peer();
        hold_esc(&mut source, &mut peer);
        assert!(source.release_held_escape());
        assert!(!source.release_held_escape());
        assert_eq!(source.parser.lone_esc_wait(), None);
        peer.write_all(b"[A").unwrap();
        assert_eq!(next(&mut source), Some(plain(KeyCode::Esc)));
        assert_eq!(
            [next(&mut source), next(&mut source)],
            bracket_then_shift_a()
        );
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn unterminated_bracketed_paste_flushes_after_idle_wait() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~unterminated body").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.paste_idle_wait().is_some());
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste(
                "unterminated body".to_string()
            )))
        );
        assert_eq!(source.parser.paste_idle_wait(), None);
        peer.write_all(b"a").unwrap();
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('a'))));
        peer.write_all(b"\r").unwrap();
        assert_eq!(next(&mut source), Some(plain(KeyCode::Enter)));
        peer.write_all(b"\x03").unwrap();
        assert_eq!(
            next(&mut source),
            Some(key(KeyCode::Char('c'), KeyModifiers::CONTROL))
        );
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn expired_paste_joins_closing_marker_that_already_arrived() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~chunk").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        peer.write_all(b" tail\x1B[201~").unwrap();
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("chunk tail".to_string())))
        );
        assert_eq!(source.parser.paste_idle_wait(), None);
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn ctrl_c_variants_break_out_of_unterminated_bracketed_paste_immediately() {
        for seq in [
            &b"\x03"[..],
            b"\x1B[99;5u",
            b"\x1B[99;5:1u",
            b"\x1B[27;5;99~",
        ] {
            let mut parser = Parser::default();
            let mut input = b"\x1B[200~body".to_vec();
            input.extend_from_slice(seq);
            input.push(b'x');
            parser.advance(&input, false);
            assert_eq!(
                parser.collect::<Vec<_>>(),
                [
                    InternalEvent::Event(Event::Paste("body".to_string())),
                    key(KeyCode::Char('c'), KeyModifiers::CONTROL),
                    plain(KeyCode::Char('x')),
                ]
            );
        }
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn nested_bracketed_paste_start_flushes_previous_body() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~first\x1B[200~second\x1B[201~", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [
                InternalEvent::Event(Event::Paste("first".to_string())),
                InternalEvent::Event(Event::Paste("second".to_string())),
            ]
        );
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn active_chunked_bracketed_paste_resets_idle_timer() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~part1", false);
        let earlier = Instant::now()
            .checked_sub(Duration::from_millis(2500))
            .unwrap();
        parser.paste_last_byte = Some(earlier);
        parser.advance(b"part2", false);
        assert!(parser.paste_idle_wait().unwrap() > Duration::from_secs(2));
        parser.advance(b"\x1B[201~", false);
        assert_eq!(
            parser.by_ref().collect::<Vec<_>>(),
            [InternalEvent::Event(Event::Paste("part1part2".to_string()))]
        );
        assert_eq!(parser.paste_idle_wait(), None);
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn late_paste_tail_with_newlines_and_end_marker_after_timeout_stays_paste_without_garbage() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~first half").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("first half".to_string())))
        );
        peer.write_all(b"\rsecond line\nthird line\r\x1B[201~z")
            .unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "\rsecond line\nthird line\r".to_string()
            )))
        );
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('z'))));
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn orphan_end_marker_after_timeout_emits_no_garbage() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~first").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("first".to_string())))
        );
        peer.write_all(b"\x1B[201~a").unwrap();
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('a'))));
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn late_paste_tail_over_1024_bytes_after_timeout_reenters_paste_without_submitting() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~head").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("head".to_string())))
        );
        let body = format!(
            "{}\r{}\n{}",
            "a".repeat(900),
            "b".repeat(500),
            "c".repeat(200)
        );
        let mut wire = body.as_bytes().to_vec();
        wire.extend_from_slice(b"\x1B[201~z");
        assert!(wire.len() > super::TTY_BUFFER_SIZE);
        peer.write_all(&wire).unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(body)))
        );
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('z'))));
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn late_paste_tail_in_two_chunks_30ms_apart_after_timeout_stays_paste() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~head").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("head".to_string())))
        );
        peer.write_all(b"second\rthird").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.paste_idle_wait().is_some());
        std::thread::sleep(Duration::from_millis(30));
        peer.write_all(b"\rfourth\x1B[201~z").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "second\rthird\rfourth".to_string()
            )))
        );
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('z'))));
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    fn late_paste_end_marker_split_across_reads_after_timeout_closes_cleanly() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~head").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("head".to_string())))
        );
        peer.write_all(b"tail\r\x1B[20").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        peer.write_all(b"1~z").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste("tail\r".to_string())))
        );
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('z'))));

        peer.write_all(b"\x1B[200~again").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.paste_last_byte = Instant::now().checked_sub(super::PASTE_IDLE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("again".to_string())))
        );
        peer.write_all(b"\x1B[20").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        peer.write_all(b"1~q").unwrap();
        assert_eq!(next(&mut source), Some(plain(KeyCode::Char('q'))));
    }
}
