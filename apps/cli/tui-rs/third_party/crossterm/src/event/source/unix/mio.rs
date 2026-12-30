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
const UNCLOSED_PASTE_WAIT: Duration = Duration::from_millis(500);
const PASTE_START: &[u8] = b"\x1B[200~";

fn is_ctrl_c_read(buffer: &[u8]) -> bool {
    matches!(buffer, b"\x03" | b"\x1b[99;5u" | b"\x1b[27;5;99~")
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

    fn expire_unclosed_paste(&mut self) -> Option<InternalEvent> {
        if self.parser.unclosed_paste_wait()? > Duration::ZERO {
            return None;
        }
        if self.input_waiting() {
            if let Ok(read_count @ 1..) = self.tty_fd.read(&mut self.tty_buffer) {
                self.parser.advance_chunk(
                    &self.tty_buffer[..read_count],
                    read_count == TTY_BUFFER_SIZE,
                    true,
                );
                return self.parser.next();
            }
        }
        self.parser.expire_unclosed_paste()
    }
}

impl EventSource for UnixInternalEventSource {
    fn try_read(&mut self, timeout: Option<Duration>) -> io::Result<Option<InternalEvent>> {
        if let Some(event) = self.parser.next() {
            return Ok(Some(event));
        }
        if let Some(event) = self.expire_held_esc() {
            return Ok(Some(event));
        }
        if let Some(event) = self.expire_unclosed_paste() {
            return Ok(Some(event));
        }

        let timeout = PollTimeout::new(timeout);

        loop {
            let wait = [
                self.parser.lone_esc_wait(),
                self.parser.unclosed_paste_wait(),
                timeout.leftover(),
            ]
            .into_iter()
            .flatten()
            .min();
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
                if let Some(event) = self.expire_held_esc() {
                    return Ok(Some(event));
                }
                if let Some(event) = self.expire_unclosed_paste() {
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
                                    self.parser.flush_unclosed_paste();
                                    if let Some(event) = self.parser.next() {
                                        return Ok(Some(event));
                                    }
                                    break;
                                }
                                Ok(read_count) => {
                                    let waiting = self.input_waiting();
                                    self.parser.advance_chunk(
                                        &self.tty_buffer[..read_count],
                                        read_count == TTY_BUFFER_SIZE,
                                        waiting,
                                    );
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
                            if (self.parser.lone_esc_wait().is_some()
                                || self.parser.unclosed_paste_wait().is_some())
                                && !self.input_waiting()
                            {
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

    fn set_lone_esc_wait(&mut self, wait: Duration) {
        self.parser.lone_esc_timeout = wait;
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
    lone_esc_timeout: Duration,
    unclosed_paste_since: Option<Instant>,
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
            lone_esc_timeout: LONE_ESC_WAIT,
            unclosed_paste_since: None,
        }
    }
}

impl Parser {
    fn advance(&mut self, buffer: &[u8], more: bool) {
        self.advance_chunk(buffer, more, false);
    }

    fn advance_chunk(&mut self, buffer: &[u8], more: bool, input_waiting: bool) {
        if self.lone_esc_since.take().is_some() && !matches!(buffer.first(), Some(b'[' | b'O')) {
            self.flush_esc();
        }
        if self.in_bracketed_paste() && is_ctrl_c_read(buffer) && !more && !input_waiting {
            self.flush_unclosed_paste();
        }
        self.advance_bytes(buffer, more);
    }

    fn advance_bytes(&mut self, buffer: &[u8], more: bool) {
        for (idx, byte) in buffer.iter().enumerate() {
            self.buffer.push(*byte);
            let more = idx + 1 < buffer.len() || more || self.buffer == b"\x1B";

            match parse_event(&self.buffer, more) {
                Ok(Some(ie)) => {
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
                }
            }
        }
        if self.buffer == b"\x1B" {
            self.lone_esc_since = Some(Instant::now());
        }
        if self.in_bracketed_paste() {
            self.unclosed_paste_since = Some(Instant::now());
        } else {
            self.unclosed_paste_since = None;
        }
    }

    fn in_bracketed_paste(&self) -> bool {
        self.buffer.starts_with(PASTE_START)
    }

    fn unclosed_paste_wait(&self) -> Option<Duration> {
        self.unclosed_paste_since
            .map(|since| UNCLOSED_PASTE_WAIT.saturating_sub(since.elapsed()))
    }

    fn expire_unclosed_paste(&mut self) -> Option<InternalEvent> {
        if self.unclosed_paste_wait()? > Duration::ZERO {
            return None;
        }
        self.flush_unclosed_paste();
        self.internal_events.pop_front()
    }

    fn flush_unclosed_paste(&mut self) -> bool {
        if !self.in_bracketed_paste() {
            self.unclosed_paste_since = None;
            return false;
        }
        self.unclosed_paste_since = None;
        let raw = std::mem::take(&mut self.buffer);
        let body = &raw[PASTE_START.len()..];
        let (paste_part, rest) = match body.iter().position(|&b| b == 0x03) {
            Some(at) => (&body[..at], &body[at..]),
            None => (body, &[][..]),
        };
        if !paste_part.is_empty() {
            let text = String::from_utf8_lossy(paste_part).to_string();
            self.internal_events
                .push_back(InternalEvent::Event(Event::Paste(text)));
        }
        if !rest.is_empty() {
            self.advance_bytes(rest, false);
        }
        true
    }

    fn lone_esc_wait(&self) -> Option<Duration> {
        self.lone_esc_since
            .map(|since| self.lone_esc_timeout.saturating_sub(since.elapsed()))
    }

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

    #[test]
    fn an_unclosed_bracketed_paste_flushes_after_its_wait_so_later_keys_work() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~unterminated paste body", false);
        assert_eq!(parser.next(), None);
        assert_eq!(parser.expire_unclosed_paste(), None);
        parser.unclosed_paste_since = Instant::now().checked_sub(super::UNCLOSED_PASTE_WAIT);
        assert_eq!(
            parser.expire_unclosed_paste(),
            Some(InternalEvent::Event(Event::Paste(
                "unterminated paste body".to_string()
            )))
        );
        assert_eq!(parser.unclosed_paste_wait(), None);
        parser.advance(b"hi\r\x03\x03", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [
                plain(KeyCode::Char('h')),
                plain(KeyCode::Char('i')),
                plain(KeyCode::Enter),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
            ]
        );
    }

    #[test]
    fn ctrl_c_breaks_out_of_an_unclosed_bracketed_paste_immediately() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~unterminated paste body", false);
        assert_eq!(parser.next(), None);
        parser.advance(b"\x03", false);
        parser.advance(b"\x03", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [
                InternalEvent::Event(Event::Paste("unterminated paste body".to_string())),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
            ]
        );
    }

    #[test]
    fn a_coalesced_ctrl_c_inside_a_timed_out_paste_still_fires_after_the_wait() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~body", false);
        parser.advance(b"hi\r\x03\x03", false);
        assert_eq!(parser.next(), None);
        parser.unclosed_paste_since = Instant::now().checked_sub(super::UNCLOSED_PASTE_WAIT);
        let first = parser.expire_unclosed_paste();
        let mut events: Vec<_> = first.into_iter().collect();
        events.extend(parser);
        assert_eq!(
            events,
            [
                InternalEvent::Event(Event::Paste("bodyhi\r".to_string())),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
                key(KeyCode::Char('c'), KeyModifiers::CONTROL),
            ]
        );
    }

    #[test]
    fn a_complete_bracketed_paste_with_ctrl_c_stays_one_paste() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~a\x03b\x1B[201~", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [InternalEvent::Event(Event::Paste("a\x03b".to_string()))]
        );
    }

    #[test]
    fn a_multi_chunk_bracketed_paste_waits_for_its_end_marker() {
        let mut parser = Parser::default();
        parser.advance(b"\x1B[200~part1", false);
        assert_eq!(parser.next(), None);
        parser.advance(b"part2\x1B[201~", false);
        assert_eq!(
            parser.collect::<Vec<_>>(),
            [InternalEvent::Event(Event::Paste("part1part2".to_string()))]
        );
    }

    #[test]
    fn a_longer_lone_esc_wait_joins_a_slow_split_arrow_and_still_flushes_after_expiry() {
        let (mut source, mut peer) = source_with_peer();
        source.set_lone_esc_wait(Duration::from_millis(500));
        peer.write_all(b"\x1B").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        std::thread::sleep(Duration::from_millis(250));
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
        peer.write_all(b"[D").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(100))).unwrap(),
            Some(plain(KeyCode::Left))
        );

        peer.write_all(b"\x1B").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        source.parser.lone_esc_since = Instant::now().checked_sub(Duration::from_millis(500));
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(plain(KeyCode::Esc))
        );
    }

    #[test]
    fn an_unclosed_bracketed_paste_source_expires_without_more_input() {
        let (mut source, mut peer) = source_with_peer();
        peer.write_all(b"\x1B[200~body").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.unclosed_paste_wait().is_some());
        source.parser.unclosed_paste_since = Instant::now().checked_sub(super::UNCLOSED_PASTE_WAIT);
        assert_eq!(
            source.try_read(Some(Duration::ZERO)).unwrap(),
            Some(InternalEvent::Event(Event::Paste("body".to_string())))
        );
        peer.write_all(b"\x03").unwrap();
        assert_eq!(
            next(&mut source),
            Some(key(KeyCode::Char('c'), KeyModifiers::CONTROL))
        );
    }
}
