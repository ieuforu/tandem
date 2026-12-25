use super::*;
use std::ptr::null_mut;

const AGENT: &str = r#"{"method":"item/agentMessage/delta","params":{"threadId":"a","turnId":"b","itemId":"c","delta":"d"}}"#;

fn parse(input: &[u8], rows: &mut [TandemWireRow], bytes: &mut [u8]) -> i32 {
    unsafe {
        tandem_decode(
            input.as_ptr(),
            input.len(),
            rows.as_mut_ptr(),
            rows.len(),
            bytes.as_mut_ptr(),
            bytes.len(),
        )
    }
}

#[test]
fn interleaved_batch_keeps_exact_offsets_and_unescaped_utf8() {
    let command = r#" {"params":{"delta":"\uD83D\uDE00\u0000你\n","itemId":"x","threadId":"t\t","turnId":"y"},"jsonrpc":"2.0","method":"item/commandExecution/outputDelta"} "#;
    let plan = AGENT.replace("agentMessage", "plan");
    let other = r#"{"id":9,"result":{}}"#;
    let input = format!("{AGENT}\r\n\n{other}\n{command}\n{plan}\n");
    let mut rows = [TandemWireRow::default(); 5];
    let mut bytes = [0xff; 64];
    assert_eq!(parse(input.as_bytes(), &mut rows, &mut bytes), 5);
    assert_eq!(rows.map(|row| row.kind), [1, 0, 0, 2, 3]);
    let mut offset = 0;
    for (line, row) in input.split_terminator('\n').zip(rows) {
        assert_eq!(row.line_start as usize, offset);
        assert_eq!(row.line_length as usize, line.len());
        offset += line.len() + 1;
    }
    assert_eq!(offset, input.len());
    assert_eq!(rows[3].thread_length, 2);
    assert_eq!(rows[3].turn_length, 1);
    assert_eq!(rows[3].item_length, 1);
    assert_eq!(rows[3].text_length, 9);
    let expected = "abcdt\tyx😀\0你\nabcd".as_bytes();
    assert_eq!(&bytes[..expected.len()], expected);
    assert_eq!(bytes[expected.len()], 0xff);
}

#[test]
fn only_lossless_notifications_are_accelerated() {
    let mut cases = vec![
        AGENT.replace("agentMessage", "other"),
        AGENT.replace(r#""d""#, "null"),
        AGENT.replace(r#""a""#, "23"),
        AGENT.replace(r#""c""#, "false"),
        AGENT.replace(r#""c""#, r#""""#),
        AGENT.replace(r#""d""#, r#""""#),
        AGENT.replace(r#""d""#, r#""\ud800""#),
        AGENT.replace(r#""delta""#, r#""extra""#),
        AGENT.replace(r#""delta""#, r#""delta":"z","delta""#),
        AGENT.replace(r#""turnId""#, r#""other":1,"turnId""#),
        format!("{AGENT}x"),
        r#"{"method":"item/agentMessage/delta","params":["a","b","c","d"]}"#.to_string(),
        r#"["2.0","item/agentMessage/delta",{"threadId":"a","turnId":"b","itemId":"c","delta":"d"}]"#.to_string(),
    ];
    for field in [
        r#""id":null"#,
        r#""id":1"#,
        r#""method":"item/agentMessage/delta""#,
        r#""unknown":true"#,
        r#""jsonrpc":"1.0""#,
        r#""jsonrpc":null"#,
    ] {
        cases.push(AGENT.replacen('{', &format!("{{{field},"), 1));
    }
    for case in cases {
        let mut bytes = [42; 32];
        let mut rows = [TandemWireRow::default()];
        let input = format!("{case}\n");
        assert_eq!(parse(input.as_bytes(), &mut rows, &mut bytes), 1);
        assert_eq!(rows[0].kind, 0, "{case}");
        assert_eq!(bytes, [42; 32]);
    }
    let mut rows = [TandemWireRow::default(); 2];
    let mut bytes = [0; 4];
    let input = [b"{\"\xff\"}\n".as_slice(), AGENT.as_bytes(), b"\n"].concat();
    assert_eq!(parse(&input, &mut rows, &mut bytes), 2);
    assert_eq!(rows.map(|r| r.kind), [0, 1]);
    assert_eq!(&bytes, b"abcd");
}

#[test]
fn errors_never_overrun_partial_outputs() {
    let input = format!("{AGENT}\n{AGENT}\n");
    let mut rows = [TandemWireRow::default(); 2];
    let mut bytes = [42; 8];
    assert_eq!(parse(input.as_bytes(), &mut rows[..1], &mut bytes), -1);
    assert_eq!(rows[1].kind, 0);
    assert_eq!(parse(input.as_bytes(), &mut rows, &mut bytes[..7]), -1);
    assert_eq!(bytes[7], 42);
    assert_eq!(parse(input.as_bytes(), &mut rows, &mut bytes), 2);
    assert_eq!(&bytes, b"abcdabcd");
    assert_eq!(parse(AGENT.as_bytes(), &mut rows, &mut bytes), -1);
    assert_eq!(parse(&[], &mut rows, &mut bytes), 0);
    let mut large = vec![b' '; MAX_BYTES - 1];
    large.push(b'\n');
    assert_eq!(parse(&large, &mut rows, &mut bytes), 1);
    large.push(b'\n');
    assert_eq!(parse(&large, &mut rows, &mut bytes), -1);
    unsafe {
        assert_eq!(
            tandem_decode(null_mut(), 1, null_mut(), 0, null_mut(), 0),
            -1
        );
        assert_eq!(
            tandem_decode(null_mut(), 0, null_mut(), 0, null_mut(), 0),
            0
        );
    }
}
