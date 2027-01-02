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
    KeyCode, KeyEventKind, KeyModifiers,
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
const PASTE_START: &[u8] = b"\x1B[200~";

fn is_standalone_ctrl_c(chunk: &[u8]) -> bool {
    if chunk == b"\x03" {
        return true;
    }
    if !(4..=32).contains(&chunk.len()) || !chunk.starts_with(b"\x1B[") {
        return false;
    }
    let body = &chunk[2..chunk.len() - 1];
    let last = chunk[chunk.len() - 1];
    if !(64..=126).contains(&last) || body.iter().any(|byte| (64..=126).contains(byte)) {
        return false;
    }
    matches!(
        parse_event(chunk, false),
        Ok(Some(InternalEvent::Event(Event::Key(key))))
            if key.code == KeyCode::Char('c')
                && key.modifiers == KeyModifiers::CONTROL
                && key.kind != KeyEventKind::Release
    )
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
}

impl EventSource for UnixInternalEventSource {
    fn try_read(&mut self, timeout: Option<Duration>) -> io::Result<Option<InternalEvent>> {
        if let Some(event) = self.parser.next() {
            return Ok(Some(event));
        }
        if let Some(event) = self.expire_held_esc() {
            return Ok(Some(event));
        }

        let timeout = PollTimeout::new(timeout);

        loop {
            let wait = match (self.parser.lone_esc_wait(), timeout.leftover()) {
                (Some(esc), Some(left)) => Some(esc.min(left)),
                (esc, left) => esc.or(left),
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
                if let Some(event) = self.expire_held_esc() {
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
                        let mut first_read = true;
                        loop {
                            match self.tty_fd.read(&mut self.tty_buffer) {
                                Ok(0) => {
                                    self.parser.flush_held_esc();
                                    if let Some(event) = self.parser.next() {
                                        return Ok(Some(event));
                                    }
                                    break;
                                }
                                Ok(read_count) => {
                                    let more = read_count == TTY_BUFFER_SIZE;
                                    let standalone = first_read && !more && !self.input_waiting();
                                    first_read = false;
                                    self.parser.advance_chunk(
                                        &self.tty_buffer[..read_count],
                                        more,
                                        standalone,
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
                                || self.parser.in_bracketed_paste())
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
        }
    }
}

impl Parser {
    fn advance(&mut self, buffer: &[u8], more: bool) {
        self.advance_chunk(buffer, more, false);
    }

    fn advance_chunk(&mut self, buffer: &[u8], more: bool, standalone: bool) {
        if self.lone_esc_since.take().is_some() && !matches!(buffer.first(), Some(b'[' | b'O')) {
            self.flush_esc();
        }
        if self.in_bracketed_paste() && standalone && is_standalone_ctrl_c(buffer) {
            self.buffer.clear();
        }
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
    }

    fn in_bracketed_paste(&self) -> bool {
        self.buffer.starts_with(PASTE_START)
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

    use serial_test::serial;

    use super::{Parser, UnixInternalEventSource, LONE_ESC_WAIT, TTY_BUFFER_SIZE};
    use crate::event::{
        source::EventSource, Event, InternalEvent, KeyCode, KeyEvent, KeyEventKind, KeyModifiers,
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

    #[cfg(feature = "bracketed-paste")]
    struct PeerWatchdog {
        done: Option<std::sync::mpsc::Sender<()>>,
        handle: Option<std::thread::JoinHandle<()>>,
    }

    #[cfg(feature = "bracketed-paste")]
    impl PeerWatchdog {
        fn start(peer: &UnixStream, timeout: Duration) -> Self {
            let killer = peer.try_clone().unwrap();
            let (tx, rx) = std::sync::mpsc::channel();
            let handle = std::thread::spawn(move || {
                if matches!(
                    rx.recv_timeout(timeout),
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout)
                ) {
                    let _ = killer.shutdown(std::net::Shutdown::Both);
                }
            });
            Self {
                done: Some(tx),
                handle: Some(handle),
            }
        }
    }

    #[cfg(feature = "bracketed-paste")]
    impl Drop for PeerWatchdog {
        fn drop(&mut self) {
            if let Some(tx) = self.done.take() {
                let _ = tx.send(());
            }
            if let Some(handle) = self.handle.take() {
                let _ = handle.join();
            }
        }
    }

    #[test]
    #[serial]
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
    #[serial]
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
    #[serial]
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
    #[serial]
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

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn a_slow_multi_chunk_bracketed_paste_waits_past_500ms_for_its_end_marker() {
        let (mut source, mut peer) = source_with_peer();
        let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
        peer.write_all(b"\x1B[200~line1\r").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        std::thread::sleep(Duration::from_millis(550));
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
        peer.write_all(b"line2\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "line1\rline2".to_string()
            )))
        );
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn a_paused_bracketed_paste_yields_none_on_timeout_and_completes_later() {
        let (mut source, mut peer) = source_with_peer();
        let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
        peer.write_all(b"\x1B[200~first half").unwrap();
        let first_wait = Instant::now();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(80))).unwrap(),
            None
        );
        let first_elapsed = first_wait.elapsed();
        assert!(
            first_elapsed >= Duration::from_millis(50) && first_elapsed < Duration::from_secs(2),
            "unexpected first mid-paste wait: {first_elapsed:?}"
        );
        let second_wait = Instant::now();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(60))).unwrap(),
            None
        );
        let second_elapsed = second_wait.elapsed();
        assert!(
            second_elapsed >= Duration::from_millis(40) && second_elapsed < Duration::from_secs(2),
            "unexpected second mid-paste wait: {second_elapsed:?}"
        );
        peer.write_all(b" second half\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "first half second half".to_string()
            )))
        );
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn a_window_resize_arrives_during_a_paused_bracketed_paste() {
        temp_env::with_var("TERM", Some("xterm-256color"), || {
            let expected_size = crate::terminal::size();
            let (mut source, mut peer) = source_with_peer();
            let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
            peer.write_all(b"\x1B[200~first half").unwrap();
            assert_eq!(
                source.try_read(Some(Duration::from_millis(20))).unwrap(),
                None
            );
            assert!(source.parser.in_bracketed_paste());
            let raiser = std::thread::spawn(|| {
                std::thread::sleep(Duration::from_millis(20));
                signal_hook::low_level::raise(signal_hook::consts::SIGWINCH).unwrap();
            });
            let resize = source.try_read(Some(Duration::from_secs(2)));
            raiser.join().unwrap();
            match expected_size {
                Ok((expected_cols, expected_rows)) => assert!(
                    matches!(
                        resize,
                        Ok(Some(InternalEvent::Event(Event::Resize(cols, rows))))
                            if (expected_cols == 0 || cols > 0)
                                && (expected_rows == 0 || rows > 0)
                    ),
                    "expected Event::Resize during paused paste, got {resize:?}"
                ),
                Err(_) => assert!(
                    resize.is_err(),
                    "expected terminal::size error on SIGWINCH without tty/tput, got {resize:?}"
                ),
            }
            assert!(source.parser.in_bracketed_paste());
            peer.write_all(b" second half\x1B[201~").unwrap();
            assert_eq!(
                next(&mut source),
                Some(InternalEvent::Event(Event::Paste(
                    "first half second half".to_string()
                )))
            );
            assert!(!source.parser.in_bracketed_paste());
            assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
        });
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn ctrl_c_breaks_out_of_unclosed_bracketed_paste() {
        let sequences: &[&[u8]] = &[
            b"\x03",
            b"\x1B[99;5u",
            b"\x1B[99;69u",
            b"\x1B[99;5:1u",
            b"\x1B[27;5;99~",
        ];
        for seq in sequences {
            let (mut source, mut peer) = source_with_peer();
            let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
            peer.write_all(b"\x1B[200~stuck").unwrap();
            assert_eq!(
                source.try_read(Some(Duration::from_millis(20))).unwrap(),
                None
            );
            assert!(source.parser.in_bracketed_paste());
            peer.write_all(seq).unwrap();
            let event = next(&mut source);
            assert!(
                matches!(
                    event,
                    Some(InternalEvent::Event(Event::Key(key)))
                        if key.code == KeyCode::Char('c')
                            && key.modifiers == KeyModifiers::CONTROL
                            && key.kind == KeyEventKind::Press
                ),
                "expected Ctrl+C breakout for {seq:?}, got {event:?}"
            );
            assert!(!source.parser.in_bracketed_paste());
            peer.write_all(b"ok").unwrap();
            assert_eq!(
                [next(&mut source), next(&mut source)],
                [
                    Some(plain(KeyCode::Char('o'))),
                    Some(plain(KeyCode::Char('k'))),
                ]
            );
            assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
        }
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn bracketed_paste_containing_ctrl_c_stays_intact() {
        let (mut source, mut peer) = source_with_peer();
        let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
        peer.write_all(b"\x1B[200~a\x03b\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste("a\x03b".to_string())))
        );

        peer.write_all(b"\x1B[200~a").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        peer.write_all(b"\x03b").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.in_bracketed_paste());
        peer.write_all(b"\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste("a\x03b".to_string())))
        );

        let pad_len = TTY_BUFFER_SIZE - 6;
        let mut boundary_chunk = Vec::with_capacity(TTY_BUFFER_SIZE + 1);
        boundary_chunk.extend_from_slice(b"\x1B[200~");
        boundary_chunk.resize(TTY_BUFFER_SIZE, b'a');
        boundary_chunk.push(0x03);
        peer.write_all(&boundary_chunk).unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.in_bracketed_paste());
        peer.write_all(b"tail\x1B[201~").unwrap();
        let mut expected = "a".repeat(pad_len);
        expected.push('\x03');
        expected.push_str("tail");
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(expected)))
        );

        peer.write_all(b"\x1B[200~pre").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        peer.write_all(b"\x1B[99;5ux").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.in_bracketed_paste());
        peer.write_all(b"\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "pre\x1B[99;5ux".to_string()
            )))
        );
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
    }

    #[cfg(feature = "bracketed-paste")]
    #[test]
    #[serial]
    fn standalone_non_ctrl_c_chunks_during_paste_do_not_break_out() {
        let (mut source, mut peer) = source_with_peer();
        let _watchdog = PeerWatchdog::start(&peer, Duration::from_secs(5));
        peer.write_all(b"\x1B[200~head").unwrap();
        assert_eq!(
            source.try_read(Some(Duration::from_millis(20))).unwrap(),
            None
        );
        assert!(source.parser.in_bracketed_paste());

        let chunks: &[&[u8]] = &[
            b"c",
            b"a",
            b"\x1B[99;1u",
            b"\x1B[27;1;99~",
            b"\x1B[99;6u",
            b"\x1B[99;5:3u",
        ];
        for chunk in chunks {
            peer.write_all(chunk).unwrap();
            assert_eq!(
                source.try_read(Some(Duration::from_millis(20))).unwrap(),
                None
            );
            assert!(source.parser.in_bracketed_paste());
        }

        peer.write_all(b"\x1B[201~").unwrap();
        assert_eq!(
            next(&mut source),
            Some(InternalEvent::Event(Event::Paste(
                "headca\x1B[99;1u\x1B[27;1;99~\x1B[99;6u\x1B[99;5:3u".to_string()
            )))
        );
        assert!(!source.parser.in_bracketed_paste());
        assert_eq!(source.try_read(Some(Duration::ZERO)).unwrap(), None);
    }
}
