//! The new ConPTY is empty. Complete its INHERIT_CURSOR handshake before
//! forwarding output to xterm or SSH, even when the tab has no input focus.
use std::{
    io::{Cursor, Read, Write},
    sync::Mutex,
};

const QUERY: &[u8; 4] = b"\x1b[6n";
const HOME: &[u8] = b"\x1b[1;1R";

/// Run on the existing PTY reader thread. Look at the first four bytes at
/// most. Once the prefix differs, the entire stream belongs to the client.
pub(super) fn after_startup<R: Read, W: Write>(
    mut reader: R,
    writer: &Mutex<Option<W>>,
) -> impl Read + use<R, W> {
    let mut prefix = Vec::with_capacity(QUERY.len());
    for expected in QUERY {
        let mut byte = [0];
        if reader.read_exact(&mut byte).is_err() {
            break;
        }
        prefix.push(byte[0]);
        if byte[0] != *expected {
            break;
        }
    }
    // Never acquire a replay/control lock for a protocol reply. If the
    // writer is busy or closed, forward the original query unchanged.
    if prefix == QUERY
        && let Ok(mut input) = writer.try_lock()
        && let Some(input) = input.as_mut()
        && input.write_all(HOME).is_ok()
    {
        prefix.clear();
    }
    Cursor::new(prefix).chain(reader)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn forward(input: impl Read, writer: &Mutex<Option<Vec<u8>>>) -> Vec<u8> {
        let mut output = Vec::new();
        after_startup(input, writer)
            .read_to_end(&mut output)
            .unwrap();
        output
    }

    #[test]
    fn answers_only_the_initial_query_across_all_splits() {
        let data = b"\x1b[6nhello\x1b[6n";
        for split in 0..=data.len() {
            let writer = Mutex::new(Some(Vec::new()));
            let input = data[..split].chain(&data[split..]);
            assert_eq!(forward(input, &writer), b"hello\x1b[6n");
            assert_eq!(writer.into_inner().unwrap().unwrap(), HOME);
        }
    }

    #[test]
    fn unrelated_later_and_partial_sequences_are_untouched() {
        let writer = Mutex::new(Some(Vec::new()));
        for data in [
            b"".as_slice(),
            b"\x1b",
            b"\x1b[6",
            b"\x1b[6z\x1b[6n",
            b"\x1b[?6n",
            b"text\x1b[6n",
            b"\xff\x00\x1b[6n",
        ] {
            assert_eq!(forward(data, &writer), data);
        }
        assert!(writer.into_inner().unwrap().unwrap().is_empty());
    }

    #[test]
    fn busy_or_closed_input_never_blocks_the_reader_or_loses_output() {
        let writer = Mutex::new(Some(Vec::new()));
        let locked = writer.lock().unwrap();
        assert_eq!(forward(QUERY.as_slice(), &writer), QUERY);
        drop(locked);
        assert_eq!(forward(QUERY.as_slice(), &Mutex::new(None)), QUERY);
    }

    #[test]
    fn failed_reply_keeps_query_and_rest_of_output() {
        let input = b"\x1b[6nhello";
        let writer = Mutex::new(Some(&mut [][..]));
        let mut output = Vec::new();
        after_startup(input.as_slice(), &writer)
            .read_to_end(&mut output)
            .unwrap();
        assert_eq!(output, input);
    }
}
