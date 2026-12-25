//! Decode only known, lossless Codex notifications. Everything else stays
//! on the original Swift path, at its original position in the stream.

use serde::de::{value::MapAccessDeserializer, MapAccess, Visitor};
use serde::{Deserialize, Deserializer};
use std::{borrow::Cow, fmt, mem::MaybeUninit, slice};

const MAX_BYTES: usize = 65536;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Event<'a> {
    #[serde(default = "version", borrow)]
    jsonrpc: Cow<'a, str>,
    #[serde(borrow)]
    method: Cow<'a, str>,
    #[serde(borrow, deserialize_with = "params_object")]
    params: Params<'a>,
}

fn version() -> Cow<'static, str> {
    Cow::Borrowed("2.0")
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Params<'a> {
    #[serde(borrow)]
    thread_id: Cow<'a, str>,
    #[serde(borrow)]
    turn_id: Cow<'a, str>,
    #[serde(borrow)]
    item_id: Cow<'a, str>,
    #[serde(borrow)]
    delta: Cow<'a, str>,
}

// Serde normally accepts a positional array for a struct. Only a keyed
// object has the same semantics as the Swift dictionary here.
fn params_object<'de, D: Deserializer<'de>>(de: D) -> Result<Params<'de>, D::Error> {
    struct Object;
    impl<'de> Visitor<'de> for Object {
        type Value = Params<'de>;

        fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
            f.write_str("an object")
        }

        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            Params::deserialize(MapAccessDeserializer::new(map))
        }
    }
    de.deserialize_map(Object)
}

fn delta(line: &[u8]) -> Option<(u32, Params<'_>)> {
    if !line.trim_ascii_start().starts_with(b"{") {
        return None;
    }
    let event: Event = serde_json::from_slice(line).ok()?;
    let kind = match event.method.as_ref() {
        "item/agentMessage/delta" => 1,
        "item/commandExecution/outputDelta" => 2,
        "item/plan/delta" => 3,
        _ => return None,
    };
    let p = event.params;
    if event.jsonrpc != "2.0"
        || p.thread_id.is_empty()
        || p.turn_id.is_empty()
        || p.item_id.is_empty()
        || p.delta.is_empty()
    {
        return None;
    }
    Some((kind, p))
}

#[repr(C)]
#[derive(Default, Copy, Clone)]
pub struct TandemWireRow {
    line_start: u32,
    line_length: u32,
    kind: u32,
    thread_length: u32,
    turn_length: u32,
    item_length: u32,
    text_length: u32,
}

fn decode(
    input: &[u8],
    rows: &mut [MaybeUninit<TandemWireRow>],
    utf8: &mut [MaybeUninit<u8>],
) -> Option<i32> {
    let mut start = 0;
    let mut offset = 0;
    let mut count = 0;
    for line in input.strip_suffix(b"\n")?.split(|&byte| byte == b'\n') {
        let slot = rows.get_mut(count)?;
        let mut row = TandemWireRow {
            line_start: start as u32,
            line_length: line.len() as u32,
            ..Default::default()
        };
        if let Some((kind, p)) = delta(line) {
            row.kind = kind;
            row.thread_length = p.thread_id.len() as u32;
            row.turn_length = p.turn_id.len() as u32;
            row.item_length = p.item_id.len() as u32;
            row.text_length = p.delta.len() as u32;
            for field in [&p.thread_id, &p.turn_id, &p.item_id, &p.delta] {
                let end = offset + field.len();
                let dest = utf8.get_mut(offset..end)?;
                for (slot, byte) in dest.iter_mut().zip(field.bytes()) {
                    slot.write(byte);
                }
                offset = end;
            }
        }
        slot.write(row);
        start += line.len() + 1;
        count += 1;
    }
    Some(count as i32)
}

/// See tandem_wire.h for the record and error contract.
///
/// # Safety
/// Buffers must be disjoint and valid for the given sizes for this call.
/// Input is initialized and immutable. Both outputs are exclusively writable.
#[no_mangle]
pub unsafe extern "C" fn tandem_decode(
    input: *const u8,
    length: usize,
    rows: *mut TandemWireRow,
    capacity: usize,
    utf8: *mut u8,
    utf8_capacity: usize,
) -> i32 {
    if length == 0 {
        return 0;
    }
    if length > MAX_BYTES
        || input.is_null()
        || rows.is_null()
        || !rows.is_aligned()
        || utf8.is_null()
    {
        return -1;
    }

    // At most one row and one output byte per input byte. Bound both
    // lengths before forming slices even when a caller offers SIZE_MAX.
    std::panic::catch_unwind(|| {
        // SAFETY: The caller guarantees disjoint, valid buffers. MaybeUninit
        // avoids assuming that the caller has initialized either output.
        unsafe {
            decode(
                slice::from_raw_parts(input, length),
                slice::from_raw_parts_mut(rows.cast(), capacity.min(length)),
                slice::from_raw_parts_mut(utf8.cast(), utf8_capacity.min(length)),
            )
        }
    })
    .ok()
    .flatten()
    .unwrap_or(-1)
}

#[cfg(test)]
mod tests;
