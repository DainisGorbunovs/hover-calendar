//! Zero-dependency pure-Rust LZMA1 (`LZMA_ALONE`) decoder supporting Apple C3's
//! EOS-less framing (`0xFFFFFFFFFFFFFFFF` header size sentinel with caller-supplied
//! exact uncompressed length).
//!
//! Used by Apple Flyover `C3MM` v2.1/v2.2 octree manifests (`style=52`) and
//! `C3M\x03` v3.7 Edgebreaker streams (`style=15`, `codec == 1`).

const PROB_INIT: u16 = 1024;
const NUM_STATES: usize = 12;
const NUM_POS_STATES_MAX: usize = 16;
const NUM_LEN_TO_POS_STATES: usize = 4;
const MAX_DICT_BYTES: usize = 64 * 1024 * 1024;
const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;

struct RangeDecoder<'a> {
    src: &'a [u8],
    pos: usize,
    range: u32,
    code: u32,
}

impl<'a> RangeDecoder<'a> {
    fn new(src: &'a [u8]) -> Result<Self, String> {
        if src.len() < 5 {
            return Err("lzma1: truncated range coder header".into());
        }
        if src[0] != 0 {
            return Err(format!("lzma1: non-zero range coder lead byte 0x{:02x}", src[0]));
        }
        let code = u32::from_be_bytes([src[1], src[2], src[3], src[4]]);
        Ok(Self {
            src,
            pos: 5,
            range: 0xFFFF_FFFF,
            code,
        })
    }

    #[inline]
    fn next_byte(&mut self) -> u8 {
        if self.pos < self.src.len() {
            let b = self.src[self.pos];
            self.pos += 1;
            b
        } else {
            0
        }
    }

    #[inline]
    fn normalize(&mut self) {
        if self.range < 0x0100_0000 {
            self.range <<= 8;
            self.code = (self.code << 8) | (self.next_byte() as u32);
        }
    }

    #[inline]
    fn decode_bit(&mut self, prob: &mut u16) -> u32 {
        let p = *prob as u32;
        let bound = (self.range >> 11) * p;
        if self.code < bound {
            self.range = bound;
            *prob = (p + ((2048 - p) >> 5)) as u16;
            self.normalize();
            0
        } else {
            self.range -= bound;
            self.code -= bound;
            *prob = (p - (p >> 5)) as u16;
            self.normalize();
            1
        }
    }

    #[inline]
    fn decode_direct_bits(&mut self, num_bits: u32) -> u32 {
        let mut res = 0u32;
        for _ in 0..num_bits {
            self.range >>= 1;
            let t = self.code.wrapping_sub(self.range);
            if (t & 0x8000_0000) == 0 {
                self.code = t;
                res = (res << 1) | 1;
            } else {
                res <<= 1;
            }
            self.normalize();
        }
        res
    }

    #[inline]
    fn bit_tree_decode(&mut self, probs: &mut [u16], num_bits: u32) -> u32 {
        let mut m = 1usize;
        for _ in 0..num_bits {
            m = (m << 1) | (self.decode_bit(&mut probs[m]) as usize);
        }
        (m as u32) - (1u32 << num_bits)
    }

    #[inline]
    fn reverse_bit_tree_decode(&mut self, probs: &mut [u16], num_bits: u32) -> u32 {
        let mut m = 1usize;
        let mut sym = 0u32;
        for i in 0..num_bits {
            let b = self.decode_bit(&mut probs[m]);
            m = (m << 1) | (b as usize);
            sym |= b << i;
        }
        sym
    }
}

struct LenDecoder {
    choice: u16,
    choice2: u16,
    low: [[u16; 8]; NUM_POS_STATES_MAX],
    mid: [[u16; 8]; NUM_POS_STATES_MAX],
    high: [u16; 256],
}

impl LenDecoder {
    fn new() -> Self {
        Self {
            choice: PROB_INIT,
            choice2: PROB_INIT,
            low: [[PROB_INIT; 8]; NUM_POS_STATES_MAX],
            mid: [[PROB_INIT; 8]; NUM_POS_STATES_MAX],
            high: [PROB_INIT; 256],
        }
    }

    fn decode(&mut self, rc: &mut RangeDecoder<'_>, pos_state: usize) -> usize {
        if rc.decode_bit(&mut self.choice) == 0 {
            rc.bit_tree_decode(&mut self.low[pos_state], 3) as usize
        } else if rc.decode_bit(&mut self.choice2) == 0 {
            8 + rc.bit_tree_decode(&mut self.mid[pos_state], 3) as usize
        } else {
            16 + rc.bit_tree_decode(&mut self.high, 8) as usize
        }
    }
}

/// Decompress an `LZMA_ALONE` stream (13-byte header + raw LZMA1 payload).
///
/// If `expected_len` is `Some(n)`, decoding stops cleanly after exactly `n` bytes —
/// matching Apple C3's EOS-less framing where header bytes `[5..13]` contain
/// `0xFFFFFFFFFFFFFFFF`.
pub fn decompress_lzma_alone(src: &[u8], expected_len: Option<usize>) -> Result<Vec<u8>, String> {
    if src.len() < 18 {
        return Err(format!("lzma1: input too short ({} bytes)", src.len()));
    }

    let props = src[0];
    if props >= 225 {
        return Err(format!("lzma1: invalid properties byte {props}"));
    }
    let lc = (props % 9) as u32;
    let rem = props / 9;
    let lp = (rem % 5) as u32;
    let pb = (rem / 5) as u32;

    let dict_size = (u32::from_le_bytes(src[1..5].try_into().unwrap()) as usize)
        .clamp(4096, MAX_DICT_BYTES);
    let hdr_uncomp = u64::from_le_bytes(src[5..13].try_into().unwrap());

    let target_len = match expected_len {
        Some(n) => {
            if n > MAX_OUTPUT_BYTES {
                return Err(format!("lzma1: expected output too large ({n} bytes)"));
            }
            Some(n)
        }
        None if hdr_uncomp != u64::MAX => {
            let n = hdr_uncomp as usize;
            if n > MAX_OUTPUT_BYTES {
                return Err(format!("lzma1: header output too large ({n} bytes)"));
            }
            Some(n)
        }
        None => None,
    };

    let mut rc = RangeDecoder::new(&src[13..])?;

    let num_lit_states = 1usize << (lc + lp);
    let mut literals = vec![PROB_INIT; num_lit_states * 0x300];
    let mut is_match = [PROB_INIT; NUM_STATES * NUM_POS_STATES_MAX];
    let mut is_rep = [PROB_INIT; NUM_STATES];
    let mut is_rep_g0 = [PROB_INIT; NUM_STATES];
    let mut is_rep_g1 = [PROB_INIT; NUM_STATES];
    let mut is_rep_g2 = [PROB_INIT; NUM_STATES];
    let mut is_rep0_long = [PROB_INIT; NUM_STATES * NUM_POS_STATES_MAX];
    let mut pos_slot_dec = [[PROB_INIT; 64]; NUM_LEN_TO_POS_STATES];
    let mut pos_decoders = [PROB_INIT; 115];
    let mut align_dec = [PROB_INIT; 16];
    let mut match_len_dec = LenDecoder::new();
    let mut rep_len_dec = LenDecoder::new();

    let pos_mask = (1usize << pb) - 1;
    let lp_mask = (1usize << lp) - 1;
    let mut state = 0usize;
    let mut rep0 = 0u32;
    let mut rep1 = 0u32;
    let mut rep2 = 0u32;
    let mut rep3 = 0u32;

    let mut out = Vec::with_capacity(target_len.unwrap_or(4096));

    loop {
        if let Some(limit) = target_len
            && out.len() >= limit
        {
            break;
        }
        if out.len() >= MAX_OUTPUT_BYTES {
            return Err("lzma1: exceeded safety output cap".into());
        }

        let pos_state = out.len() & pos_mask;
        let is_match_idx = (state << 4) + pos_state;

        if rc.decode_bit(&mut is_match[is_match_idx]) == 0 {
            // Literal
            let prev_byte = out.last().copied().unwrap_or(0) as usize;
            let lit_state = ((out.len() & lp_mask) << lc) + (prev_byte >> (8 - lc));
            let lit_probs = &mut literals[lit_state * 0x300..(lit_state + 1) * 0x300];

            let mut sym = 1usize;
            if state < 7 {
                while sym < 0x100 {
                    sym = (sym << 1) | (rc.decode_bit(&mut lit_probs[sym]) as usize);
                }
            } else {
                let dist = (rep0 as usize) + 1;
                let mut match_byte = if dist <= out.len() {
                    out[out.len() - dist]
                } else {
                    0
                };
                while sym < 0x100 {
                    let match_bit = ((match_byte >> 7) & 1) as usize;
                    match_byte <<= 1;
                    let idx = 0x100 + (match_bit << 8) + sym;
                    let bit = rc.decode_bit(&mut lit_probs[idx]) as usize;
                    sym = (sym << 1) | bit;
                    if match_bit != bit {
                        while sym < 0x100 {
                            sym = (sym << 1) | (rc.decode_bit(&mut lit_probs[sym]) as usize);
                        }
                        break;
                    }
                }
            }
            out.push((sym & 0xFF) as u8);
            state = match state {
                0..=3 => 0,
                4..=9 => state - 3,
                _ => state - 6,
            };
        } else {
            let len: usize;
            if rc.decode_bit(&mut is_rep[state]) == 1 {
                if rc.decode_bit(&mut is_rep_g0[state]) == 0 {
                    if rc.decode_bit(&mut is_rep0_long[is_match_idx]) == 0 {
                        // ShortRep (1 byte)
                        state = if state < 7 { 9 } else { 11 };
                        let dist = (rep0 as usize) + 1;
                        if dist > out.len() {
                            return Err(format!(
                                "lzma1: invalid short-rep distance {dist} at offset {}",
                                out.len()
                            ));
                        }
                        let b = out[out.len() - dist];
                        out.push(b);
                        continue;
                    }
                } else {
                    let dist = if rc.decode_bit(&mut is_rep_g1[state]) == 0 {
                        rep1
                    } else if rc.decode_bit(&mut is_rep_g2[state]) == 0 {
                        let d = rep2;
                        rep2 = rep1;
                        d
                    } else {
                        let d = rep3;
                        rep3 = rep2;
                        rep2 = rep1;
                        d
                    };
                    rep1 = rep0;
                    rep0 = dist;
                }
                len = 2 + rep_len_dec.decode(&mut rc, pos_state);
                state = if state < 7 { 8 } else { 11 };
            } else {
                rep3 = rep2;
                rep2 = rep1;
                rep1 = rep0;
                len = 2 + match_len_dec.decode(&mut rc, pos_state);
                state = if state < 7 { 7 } else { 10 };

                let len_state = (len - 2).min(NUM_LEN_TO_POS_STATES - 1);
                let pos_slot = rc.bit_tree_decode(&mut pos_slot_dec[len_state], 6);
                let dist = if pos_slot < 4 {
                    pos_slot
                } else {
                    let num_direct = (pos_slot >> 1) - 1;
                    let mut d = (2 | (pos_slot & 1)) << num_direct;
                    if pos_slot < 14 {
                        let base = (d - pos_slot) as usize;
                        d += rc.reverse_bit_tree_decode(&mut pos_decoders[base..], num_direct);
                    } else {
                        d += rc.decode_direct_bits(num_direct - 4) << 4;
                        d += rc.reverse_bit_tree_decode(&mut align_dec, 4);
                    }
                    d
                };
                if dist == 0xFFFF_FFFF {
                    break;
                }
                rep0 = dist;
            }

            let dist = (rep0 as usize) + 1;
            if dist > out.len() || dist > dict_size {
                return Err(format!(
                    "lzma1: invalid match distance {dist} (out={}, dict={dict_size})",
                    out.len()
                ));
            }
            let max_copy = match target_len {
                Some(limit) => len.min(limit.saturating_sub(out.len())),
                None => len,
            };
            for _ in 0..max_copy {
                let b = out[out.len() - dist];
                out.push(b);
            }
        }
    }

    if let Some(limit) = target_len
        && out.len() != limit
    {
        return Err(format!(
            "lzma1: decoded {} bytes, expected {limit}",
            out.len()
        ));
    }

    Ok(out)
}
