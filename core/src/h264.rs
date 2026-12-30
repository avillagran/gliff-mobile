//! H.264 byte streams. gliff servers send Annex B access units with the SPS
//! and PPS in front of every keyframe; Apple's decoder wants the parameter
//! sets apart and each NAL unit behind its length.

/// The SPS and PPS of a stream, without start codes.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ParameterSets {
    pub sps: Vec<u8>,
    pub pps: Vec<u8>,
}

const NAL_SPS: u8 = 7;
const NAL_PPS: u8 = 8;
const NAL_AUD: u8 = 9;

/// The NAL units of an Annex B stream, without start codes.
pub fn nal_units(stream: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= stream.len() {
        if stream[i..i + 3] == [0, 0, 1] {
            starts.push(i);
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut units = Vec::with_capacity(starts.len());
    for (n, &start) in starts.iter().enumerate() {
        let end = starts.get(n + 1).copied().unwrap_or(stream.len());
        let mut unit = &stream[start + 3..end];
        // Zeros before the next start code belong to it, and a NAL unit
        // never ends in one.
        while let [rest @ .., 0] = unit {
            unit = rest;
        }
        if !unit.is_empty() {
            units.push(unit);
        }
    }
    units
}

/// An access unit with each NAL unit behind a 4-byte big-endian length, and
/// the parameter sets it carried, which are left out of the data.
pub fn length_prefixed(stream: &[u8]) -> (Vec<u8>, Option<ParameterSets>) {
    let mut out = Vec::with_capacity(stream.len() + 16);
    let (mut sps, mut pps) = (None, None);
    for unit in nal_units(stream) {
        match unit[0] & 0x1f {
            NAL_SPS => sps = Some(unit.to_vec()),
            NAL_PPS => pps = Some(unit.to_vec()),
            NAL_AUD => {}
            _ => {
                out.extend_from_slice(&(unit.len() as u32).to_be_bytes());
                out.extend_from_slice(unit);
            }
        }
    }
    let sets = sps.zip(pps).map(|(sps, pps)| ParameterSets { sps, pps });
    (out, sets)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_both_start_code_lengths() {
        let stream = [
            0, 0, 0, 1, 0x67, 1, 2, 0, 0, 0, 1, 0x68, 3, 0, 0, 1, 0x65, 9, 0, 0, 3, 1,
        ];
        assert_eq!(
            nal_units(&stream),
            [&[0x67, 1, 2][..], &[0x68, 3], &[0x65, 9, 0, 0, 3, 1]]
        );
        let (data, sets) = length_prefixed(&stream);
        assert_eq!(data, [0, 0, 0, 6, 0x65, 9, 0, 0, 3, 1]);
        assert_eq!(
            sets,
            Some(ParameterSets {
                sps: vec![0x67, 1, 2],
                pps: vec![0x68, 3]
            })
        );
    }

    #[test]
    fn a_plain_frame_carries_no_parameter_sets() {
        let (data, sets) = length_prefixed(&[0, 0, 1, 0x41, 7]);
        assert_eq!((data, sets), (vec![0, 0, 0, 2, 0x41, 7], None));
        assert_eq!(length_prefixed(&[]), (vec![], None));
        assert_eq!(length_prefixed(&[1, 2, 3]), (vec![], None));
    }
}
