use std::time::Duration;

use crossterm_winapi::{Console, Handle, InputRecord};
use winapi::um::{
    consoleapi::ReadConsoleInputW,
    wincon::{
        FOCUS_EVENT, INPUT_RECORD, KEY_EVENT, MENU_EVENT, MOUSE_EVENT, WINDOW_BUFFER_SIZE_EVENT,
    },
};

use crate::event::{
    sys::windows::{parse::MouseButtonsPressed, poll::WinApiPoll},
    Event,
};

#[cfg(feature = "event-stream")]
use crate::event::sys::Waker;
use crate::event::{
    source::EventSource,
    sys::windows::parse::{handle_key_event, handle_mouse_event},
    timeout::PollTimeout,
    InternalEvent,
};

pub(crate) struct WindowsEventSource {
    input: Handle,
    console: Console,
    poll: WinApiPoll,
    surrogate_buffer: Option<u16>,
    mouse_buttons_pressed: MouseButtonsPressed,
}

impl WindowsEventSource {
    pub(crate) fn new() -> std::io::Result<WindowsEventSource> {
        let input = Handle::current_in_handle()?;
        let console = Console::from(input.clone());
        Ok(WindowsEventSource {
            input,
            console,

            #[cfg(not(feature = "event-stream"))]
            poll: WinApiPoll::new(),
            #[cfg(feature = "event-stream")]
            poll: WinApiPoll::new()?,

            surrogate_buffer: None,
            mouse_buttons_pressed: MouseButtonsPressed::default(),
        })
    }
}

fn read_known_input_record(input: &Handle) -> std::io::Result<Option<InputRecord>> {
    let mut record = INPUT_RECORD::default();
    let mut read = 0;
    if unsafe { ReadConsoleInputW(**input, &mut record, 1, &mut read) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    if read == 0 {
        return Ok(None);
    }
    Ok(match record.EventType {
        KEY_EVENT | MOUSE_EVENT | WINDOW_BUFFER_SIZE_EVENT | FOCUS_EVENT | MENU_EVENT => {
            Some(InputRecord::from(record))
        }
        _ => None,
    })
}

impl EventSource for WindowsEventSource {
    fn try_read(&mut self, timeout: Option<Duration>) -> std::io::Result<Option<InternalEvent>> {
        let poll_timeout = PollTimeout::new(timeout);

        loop {
            if let Some(event_ready) = self.poll.poll(poll_timeout.leftover())? {
                let number = self.console.number_of_console_input_events()?;
                if event_ready && number != 0 {
                    let event = match read_known_input_record(&self.input)? {
                        Some(InputRecord::KeyEvent(record)) => {
                            handle_key_event(record, &mut self.surrogate_buffer)
                        }
                        Some(InputRecord::MouseEvent(record)) => {
                            let mouse_event =
                                handle_mouse_event(record, &self.mouse_buttons_pressed);
                            self.mouse_buttons_pressed = MouseButtonsPressed {
                                left: record.button_state.left_button(),
                                right: record.button_state.right_button(),
                                middle: record.button_state.middle_button(),
                            };

                            mouse_event
                        }
                        Some(InputRecord::WindowBufferSizeEvent(record)) => {
                            // windows starts counting at 0, unix at 1, add one to replicate unix behaviour.
                            Some(Event::Resize(
                                (record.size.x as i32 + 1) as u16,
                                (record.size.y as i32 + 1) as u16,
                            ))
                        }
                        Some(InputRecord::FocusEvent(record)) => {
                            let event = if record.set_focus {
                                Event::FocusGained
                            } else {
                                Event::FocusLost
                            };
                            Some(event)
                        }
                        _ => None,
                    };

                    if let Some(event) = event {
                        return Ok(Some(InternalEvent::Event(event)));
                    }
                }
            }

            if poll_timeout.elapsed() {
                return Ok(None);
            }
        }
    }

    #[cfg(feature = "event-stream")]
    fn waker(&self) -> Waker {
        self.poll.waker()
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use crossterm_winapi::Handle;
    use winapi::um::{
        consoleapi::AllocConsole,
        wincon::{FlushConsoleInputBuffer, WriteConsoleInputW, INPUT_RECORD, KEY_EVENT},
    };

    use super::WindowsEventSource;
    use crate::event::{
        source::EventSource, Event, InternalEvent, KeyCode, KeyEvent, KeyModifiers,
    };

    fn console_input() -> Handle {
        Handle::current_in_handle()
            .or_else(|_| {
                if unsafe { AllocConsole() } == 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Handle::current_in_handle()
            })
            .expect("console input buffer")
    }

    fn key_down(ch: char) -> INPUT_RECORD {
        let mut record = INPUT_RECORD {
            EventType: KEY_EVENT,
            ..INPUT_RECORD::default()
        };
        let key = unsafe { record.Event.KeyEvent_mut() };
        key.bKeyDown = 1;
        key.wRepeatCount = 1;
        key.wVirtualKeyCode = ch.to_ascii_uppercase() as u16;
        unsafe { *key.uChar.UnicodeChar_mut() = ch as u16 };
        record
    }

    #[test]
    fn unknown_input_record_type_is_skipped() {
        let input = console_input();
        assert_ne!(unsafe { FlushConsoleInputBuffer(*input) }, 0);
        let records = [INPUT_RECORD::default(), key_down('a')];
        assert_eq!(records[0].EventType, 0);
        let mut written = 0;
        assert_ne!(
            unsafe {
                WriteConsoleInputW(*input, records.as_ptr(), records.len() as u32, &mut written)
            },
            0
        );
        assert_eq!(written, 2);

        let mut source = WindowsEventSource::new().expect("event source");
        let event = source
            .try_read(Some(Duration::from_secs(5)))
            .expect("read console input");

        assert_eq!(
            event,
            Some(InternalEvent::Event(Event::Key(KeyEvent::new(
                KeyCode::Char('a'),
                KeyModifiers::NONE
            ))))
        );
    }
}
