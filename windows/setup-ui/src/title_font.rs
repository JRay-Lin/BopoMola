//! Embedded Songti subset font (`Shanjie Setup Serif`) for `windows/setup-ui` headings.
//!
//! Runtime code on Windows only wraps `AddFontMemResourceEx` / `RemoveFontMemResourceEx` in an
//! RAII guard. All SFNT parsing and audit checks live strictly inside `#[cfg(test)]` so zero
//! font-parsing code is compiled into shipping binaries.

pub const TITLE_FONT_FACE: &str = "Shanjie Setup Serif";
pub const TITLE_FONT_FALLBACK_FACE: &str = "PMingLiU";
pub const TITLE_FONT_BYTES: &[u8] = include_bytes!("../assets/shanjie-setup-serif.ttf");
pub const MAX_EMBEDDED_FONT_BYTES: usize = 81_920;

#[cfg(windows)]
use windows_sys::Win32::Foundation::HANDLE;
#[cfg(windows)]
use windows_sys::Win32::Graphics::Gdi::{AddFontMemResourceEx, RemoveFontMemResourceEx};

/// Process-private GDI memory font resource guard (`AddFontMemResourceEx` / `RemoveFontMemResourceEx`).
#[cfg(windows)]
pub struct EmbeddedTitleFont(HANDLE);

#[cfg(windows)]
impl EmbeddedTitleFont {
    /// Registers [`TITLE_FONT_BYTES`] into the current process's private GDI font table.
    ///
    /// Fails closed (returns `None`) if the byte slice is empty, exceeds `u32::MAX`, or GDI
    /// reports zero added font faces.
    pub fn load() -> Option<Self> {
        let len = u32::try_from(TITLE_FONT_BYTES.len()).ok()?;
        if len == 0 {
            return None;
        }
        let mut num_fonts: u32 = 0;
        // SAFETY: `TITLE_FONT_BYTES` is a static, non-empty slice whose byte length fits in `u32`;
        // `pvReserved` must be null per Win32 `AddFontMemResourceEx` contract, and `num_fonts` is a
        // valid stack `u32` receiving the count of installed faces.
        let handle = unsafe {
            AddFontMemResourceEx(
                TITLE_FONT_BYTES.as_ptr().cast(),
                len,
                std::ptr::null(),
                &mut num_fonts,
            )
        };
        if handle.is_null() {
            return None;
        }
        if num_fonts == 0 {
            // SAFETY: `handle` was returned non-null by `AddFontMemResourceEx` above.
            unsafe {
                RemoveFontMemResourceEx(handle);
            }
            return None;
        }
        Some(Self(handle))
    }
}

#[cfg(windows)]
impl Drop for EmbeddedTitleFont {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` is a live handle returned by `AddFontMemResourceEx`.
            unsafe {
                RemoveFontMemResourceEx(self.0);
            }
            self.0 = std::ptr::null_mut();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::headings;
    use std::collections::{BTreeMap, BTreeSet};

    const SFNT_MAGIC_TTF: u32 = 0x0001_0000;
    const HEAD_CHECKSUM_MAGIC: u32 = 0xB1B0_AFBA;
    const ALLOWED_TABLES: [[u8; 4]; 10] = [
        *b"OS/2",
        *b"cmap",
        *b"glyf",
        *b"head",
        *b"hhea",
        *b"hmtx",
        *b"loca",
        *b"maxp",
        *b"name",
        *b"post",
    ];

    fn be_u16(bytes: &[u8], off: usize) -> u16 {
        u16::from_be_bytes([bytes[off], bytes[off + 1]])
    }

    fn be_i16(bytes: &[u8], off: usize) -> i16 {
        i16::from_be_bytes([bytes[off], bytes[off + 1]])
    }

    fn be_u32(bytes: &[u8], off: usize) -> u32 {
        u32::from_be_bytes([bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]])
    }

    fn sfnt_checksum(data: &[u8]) -> u32 {
        let mut sum: u32 = 0;
        let mut chunks = data.chunks_exact(4);
        for c in &mut chunks {
            sum = sum.wrapping_add(u32::from_be_bytes([c[0], c[1], c[2], c[3]]));
        }
        let rem = chunks.remainder();
        if !rem.is_empty() {
            let mut tail = [0u8; 4];
            tail[..rem.len()].copy_from_slice(rem);
            sum = sum.wrapping_add(u32::from_be_bytes(tail));
        }
        sum
    }

    fn parse_sfnt_tables(data: &[u8]) -> BTreeMap<[u8; 4], &[u8]> {
        assert!(data.len() >= 12, "SFNT header truncated");
        let sfnt_ver = be_u32(data, 0);
        assert_eq!(sfnt_ver, SFNT_MAGIC_TTF, "expected TrueType SFNT magic 0x00010000");

        let num_tables = be_u16(data, 4) as usize;
        assert!(num_tables > 0, "SFNT numTables must be > 0");
        let dir_end = 12 + num_tables * 16;
        assert!(data.len() >= dir_end, "SFNT table directory truncated");

        let search_range = be_u16(data, 6);
        let entry_selector = be_u16(data, 8);
        let range_shift = be_u16(data, 10);

        let exp_entry_sel = (num_tables as u32).ilog2() as u16;
        let exp_search_range = (1u16 << exp_entry_sel) * 16;
        let exp_range_shift = (num_tables as u16) * 16 - exp_search_range;
        assert_eq!(search_range, exp_search_range, "invalid SFNT searchRange");
        assert_eq!(entry_selector, exp_entry_sel, "invalid SFNT entrySelector");
        assert_eq!(range_shift, exp_range_shift, "invalid SFNT rangeShift");

        let mut tables = BTreeMap::new();
        let mut prev_tag: Option<[u8; 4]> = None;
        let mut spans: Vec<(usize, usize, [u8; 4])> = Vec::with_capacity(num_tables);

        for i in 0..num_tables {
            let rec = 12 + i * 16;
            let tag: [u8; 4] = data[rec..rec + 4].try_into().unwrap();
            if let Some(prev) = prev_tag {
                assert!(tag > prev, "SFNT table directory not strictly sorted at {tag:?}");
            }
            prev_tag = Some(tag);

            let csum = be_u32(data, rec + 4);
            let offset = be_u32(data, rec + 8) as usize;
            let length = be_u32(data, rec + 12) as usize;
            assert_eq!(offset % 4, 0, "SFNT table {tag:?} offset not 4-byte aligned");
            assert!(offset >= dir_end, "SFNT table {tag:?} overlaps directory");
            let end = offset.checked_add(length).expect("table end overflow");
            assert!(end <= data.len(), "SFNT table {tag:?} out of bounds");

            let slice = &data[offset..end];
            let got_csum = if &tag == b"head" {
                assert!(slice.len() >= 54, "head table too short");
                let mut zeroed = slice.to_vec();
                zeroed[8..12].copy_from_slice(&[0u8; 4]);
                sfnt_checksum(&zeroed)
            } else {
                sfnt_checksum(slice)
            };
            assert_eq!(got_csum, csum, "checksum mismatch for table {tag:?}");

            let pad = (4 - (length % 4)) % 4;
            spans.push((offset, end + pad, tag));
            tables.insert(tag, slice);
        }

        spans.sort_by_key(|s| (s.0, s.1));
        for w in spans.windows(2) {
            assert!(
                w[1].0 >= w[0].1,
                "overlapping SFNT tables {:?} and {:?}",
                w[0].2,
                w[1].2
            );
        }

        tables
    }

    fn decode_utf16_be(bytes: &[u8]) -> String {
        assert_eq!(bytes.len() % 2, 0, "UTF-16BE string byte length must be even");
        let units: Vec<u16> = bytes
            .chunks_exact(2)
            .map(|c| u16::from_be_bytes([c[0], c[1]]))
            .collect();
        String::from_utf16(&units).expect("valid UTF-16BE string in name table")
    }

    fn parse_name_table(name_data: &[u8]) -> BTreeMap<u16, String> {
        assert!(name_data.len() >= 6, "name table truncated");
        let format = be_u16(name_data, 0);
        assert_eq!(format, 0, "expected Format 0 name table");
        let count = be_u16(name_data, 2) as usize;
        let string_offset = be_u16(name_data, 4) as usize;
        let header_end = 6 + count * 12;
        assert!(
            string_offset >= header_end && string_offset <= name_data.len(),
            "invalid name table stringOffset"
        );

        let mut out = BTreeMap::new();
        let mut prev_name_id: Option<u16> = None;
        for i in 0..count {
            let rec = 6 + i * 12;
            let platform_id = be_u16(name_data, rec);
            let encoding_id = be_u16(name_data, rec + 2);
            let language_id = be_u16(name_data, rec + 4);
            let name_id = be_u16(name_data, rec + 6);
            let length = be_u16(name_data, rec + 8) as usize;
            let offset = be_u16(name_data, rec + 10) as usize;

            assert_eq!(
                (platform_id, encoding_id, language_id),
                (3, 1, 0x0409),
                "unexpected name record tuple ({platform_id}, {encoding_id}, 0x{language_id:04X}) for nameID {name_id}"
            );
            if let Some(prev) = prev_name_id {
                assert!(
                    name_id > prev,
                    "name records not strictly ascending at nameID {name_id}"
                );
            }
            prev_name_id = Some(name_id);

            let start = string_offset.checked_add(offset).expect("name string start overflow");
            let end = start.checked_add(length).expect("name string end overflow");
            assert!(end <= name_data.len(), "nameID {name_id} string out of bounds");
            let decoded = decode_utf16_be(&name_data[start..end]);
            out.insert(name_id, decoded);
        }
        out
    }

    fn parse_cmap_codepoints(cmap: &[u8]) -> BTreeMap<u32, u32> {
        assert!(cmap.len() >= 4, "cmap table truncated");
        let num_sub = be_u16(cmap, 2) as usize;
        assert!(cmap.len() >= 4 + num_sub * 8, "cmap directory truncated");

        let mut subtables = Vec::with_capacity(num_sub);
        for i in 0..num_sub {
            let rec = 4 + i * 8;
            let pid = be_u16(cmap, rec);
            let eid = be_u16(cmap, rec + 2);
            let soff = be_u32(cmap, rec + 4) as usize;
            assert!(soff + 2 <= cmap.len(), "cmap subtable offset out of bounds");
            let fmt = be_u16(cmap, soff);
            subtables.push((pid, eid, fmt, soff));
        }

        let mut chosen: Vec<_> = subtables
            .iter()
            .copied()
            .filter(|&(pid, eid, fmt, _)| pid == 3 && (eid == 1 || eid == 10) && (fmt == 4 || fmt == 12))
            .collect();
        if chosen.is_empty() {
            chosen = subtables
                .iter()
                .copied()
                .filter(|&(pid, _, fmt, _)| pid == 0 && (fmt == 4 || fmt == 12))
                .collect();
        }
        assert!(!chosen.is_empty(), "no supported Unicode Format 4/12 cmap subtable");

        let mut map = BTreeMap::new();
        for (_pid, _eid, fmt, soff) in chosen {
            if fmt == 12 {
                assert!(soff + 16 <= cmap.len(), "cmap Format 12 header truncated");
                let n_groups = be_u32(cmap, soff + 12) as usize;
                assert!(soff + 16 + n_groups * 12 <= cmap.len(), "cmap Format 12 groups truncated");
                for i in 0..n_groups {
                    let g = soff + 16 + i * 12;
                    let start = be_u32(cmap, g);
                    let end = be_u32(cmap, g + 4);
                    let start_gid = be_u32(cmap, g + 8);
                    for cp in start..=end {
                        let gid = start_gid + (cp - start);
                        if gid != 0 {
                            map.insert(cp, gid);
                        }
                    }
                }
            } else if fmt == 4 {
                assert!(soff + 16 <= cmap.len(), "cmap Format 4 header truncated");
                let seg_x2 = be_u16(cmap, soff + 6) as usize;
                assert_eq!(seg_x2 % 2, 0);
                let seg_cnt = seg_x2 / 2;
                let end_base = soff + 14;
                let start_base = soff + 16 + seg_x2;
                let delta_base = soff + 16 + 2 * seg_x2;
                let ro_base = soff + 16 + 3 * seg_x2;
                assert!(ro_base + seg_x2 <= cmap.len(), "cmap Format 4 arrays truncated");

                for idx in 0..seg_cnt {
                    let start = be_u16(cmap, start_base + idx * 2);
                    let end = be_u16(cmap, end_base + idx * 2);
                    if start == 0xFFFF {
                        break;
                    }
                    let delta = be_i16(cmap, delta_base + idx * 2) as u16;
                    let ro = be_u16(cmap, ro_base + idx * 2) as usize;
                    for cp in start..=end {
                        let gid = if ro == 0 {
                            cp.wrapping_add(delta)
                        } else {
                            let addr = ro_base + idx * 2 + ro + ((cp - start) as usize) * 2;
                            assert!(addr + 2 <= cmap.len(), "cmap Format 4 glyphIdArray out of bounds");
                            let raw = be_u16(cmap, addr);
                            if raw == 0 {
                                0
                            } else {
                                raw.wrapping_add(delta)
                            }
                        };
                        if gid != 0 {
                            map.insert(u32::from(cp), u32::from(gid));
                        }
                    }
                }
            }
        }
        map
    }

    #[test]
    fn embedded_font_passes_sfnt_security_license_bold_and_closed_cmap_audit() {
        assert!(
            !TITLE_FONT_BYTES.is_empty() && TITLE_FONT_BYTES.len() <= MAX_EMBEDDED_FONT_BYTES,
            "embedded font size {} outside 1..={MAX_EMBEDDED_FONT_BYTES}",
            TITLE_FONT_BYTES.len()
        );
        assert_eq!(
            sfnt_checksum(TITLE_FONT_BYTES),
            HEAD_CHECKSUM_MAGIC,
            "whole-font SFNT checksum failed"
        );

        let tables = parse_sfnt_tables(TITLE_FONT_BYTES);
        let expected_tags: BTreeSet<[u8; 4]> = ALLOWED_TABLES.into_iter().collect();
        let actual_tags: BTreeSet<[u8; 4]> = tables.keys().copied().collect();
        assert_eq!(actual_tags, expected_tags, "SFNT table allowlist mismatch");

        let head = tables[b"head"];
        let os2 = tables[b"OS/2"];
        let maxp = tables[b"maxp"];
        let name = tables[b"name"];
        let cmap = tables[b"cmap"];

        // Bold metrics & glyph budget checks.
        assert!(os2.len() >= 78, "OS/2 table too short");
        let us_weight_class = be_u16(os2, 4);
        let fs_selection = be_u16(os2, 62);
        let mac_style = be_u16(head, 44);
        assert_eq!(us_weight_class, 700, "OS/2.usWeightClass must be 700 (Bold)");
        assert_ne!(fs_selection & 0x0020, 0, "OS/2.fsSelection BOLD bit must be set");
        assert_eq!(fs_selection & 0x0040, 0, "OS/2.fsSelection REGULAR bit must be clear");
        assert_ne!(mac_style & 0x0001, 0, "head.macStyle BOLD bit must be set");

        assert!(maxp.len() >= 6, "maxp table too short");
        let num_glyphs = be_u16(maxp, 4);
        assert!(
            (1..=64).contains(&num_glyphs),
            "maxp.numGlyphs={num_glyphs} outside 1..=64"
        );

        // Name table + SIL OFL 1.1 checks.
        let names = parse_name_table(name);
        assert_eq!(
            names.get(&1).map(String::as_str),
            Some(TITLE_FONT_FACE),
            "nameID 1 must equal TITLE_FONT_FACE"
        );
        assert!(
            TITLE_FONT_FACE.encode_utf16().count() < 32,
            "TITLE_FONT_FACE must fit inside Win32 LF_FACESIZE (32)"
        );
        let copyright = names.get(&0).expect("missing nameID 0 (Copyright)");
        assert!(!copyright.is_empty() && copyright.contains("Copyright"));

        for id in [1u16, 2, 3, 4, 6] {
            let val = names
                .get(&id)
                .unwrap_or_else(|| panic!("missing nameID {id}"));
            let low = val.to_ascii_lowercase();
            assert!(!low.contains("noto"), "nameID {id} leaked 'noto': {val:?}");
            assert!(
                !low.contains("source han"),
                "nameID {id} leaked 'source han': {val:?}"
            );
            assert!(!low.contains("/users/"), "nameID {id} leaked local path: {val:?}");
            assert!(!low.contains("/home/"), "nameID {id} leaked local path: {val:?}");
            assert!(!low.contains("c:\\"), "nameID {id} leaked Windows path: {val:?}");
        }

        let expected_ofl = include_str!("../../../LICENSES/NotoSerifTC-OFL-1.1.txt")
            .replace("\r\n", "\n")
            .replace('\r', "\n");
        assert_eq!(
            names.get(&13).map(String::as_str),
            Some(expected_ofl.as_str()),
            "nameID 13 must match LICENSES/NotoSerifTC-OFL-1.1.txt verbatim"
        );
        assert_eq!(
            names.get(&14).map(String::as_str),
            Some("https://openfontlicense.org"),
            "nameID 14 must be https://openfontlicense.org"
        );

        // Exact closed-set cmap equality against portable headings::all_title_heading_samples().
        let cmap_map = parse_cmap_codepoints(cmap);
        let mut expected_cps = BTreeSet::new();
        for sample in headings::all_title_heading_samples() {
            for ch in sample.chars() {
                let cp = ch as u32;
                let gid = cmap_map
                    .get(&cp)
                    .copied()
                    .unwrap_or_else(|| panic!("missing cmap glyph for U+{cp:04X} ({ch:?})"));
                assert_ne!(gid, 0, "U+{cp:04X} ({ch:?}) mapped to .notdef (GID 0)");
                expected_cps.insert(cp);
            }
        }
        let actual_cps: BTreeSet<u32> = cmap_map.keys().copied().collect();
        assert_eq!(
            actual_cps, expected_cps,
            "cmap codepoints must match headings::all_title_heading_samples() exactly"
        );
    }

    #[cfg(windows)]
    #[test]
    fn embedded_title_font_loads_resolves_in_gdi_and_covers_all_heading_glyphs() {
        use crate::sys_win::wide_nul;
        use crate::theme::{pt_to_lf_height, TITLE_PT};
        use windows_sys::Win32::Graphics::Gdi::{
            CreateCompatibleDC, CreateFontW, DeleteDC, DeleteObject, GetGlyphIndicesW,
            GetTextFaceW, GetTextMetricsW, SelectObject, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS,
            DEFAULT_CHARSET, DEFAULT_PITCH, FF_DONTCARE, GDI_ERROR, GGI_MARK_NONEXISTING_GLYPHS,
            HGDIOBJ, OUT_OUTLINE_PRECIS, TEXTMETRICW,
        };

        let font = EmbeddedTitleFont::load().expect("AddFontMemResourceEx must load embedded TTF");
        let face_w = wide_nul(TITLE_FONT_FACE);
        let lf_height = pt_to_lf_height(TITLE_PT, 96);

        // SAFETY: self-contained GDI offscreen DC + font selection + read-only font metrics/glyph
        // queries, followed by restoring the previous object and deleting owned GDI objects.
        unsafe {
            let hfont = CreateFontW(
                lf_height,
                0,
                0,
                0,
                700,
                0,
                0,
                0,
                DEFAULT_CHARSET as u32,
                OUT_OUTLINE_PRECIS as u32,
                CLIP_DEFAULT_PRECIS as u32,
                CLEARTYPE_QUALITY as u32,
                (DEFAULT_PITCH | FF_DONTCARE) as u32,
                face_w.as_ptr(),
            );
            assert!(!hfont.is_null(), "CreateFontW returned null for {TITLE_FONT_FACE}");

            let hdc = CreateCompatibleDC(std::ptr::null_mut());
            assert!(!hdc.is_null(), "CreateCompatibleDC returned null");

            let prev = SelectObject(hdc, hfont as HGDIOBJ);
            assert!(!prev.is_null(), "SelectObject failed");

            let mut face_buf = [0u16; 64];
            let face_len = GetTextFaceW(hdc, face_buf.len() as i32, face_buf.as_mut_ptr());
            let mut tm: TEXTMETRICW = std::mem::zeroed();
            let tm_ok = GetTextMetricsW(hdc, &mut tm);

            let mut utf16_units = BTreeSet::new();
            for sample in headings::all_title_heading_samples() {
                for unit in sample.encode_utf16() {
                    utf16_units.insert(unit);
                }
            }
            let units: Vec<u16> = utf16_units.into_iter().collect();
            let mut gids = vec![0u16; units.len()];
            let gdi_ret = GetGlyphIndicesW(
                hdc,
                units.as_ptr(),
                units.len() as i32,
                gids.as_mut_ptr(),
                GGI_MARK_NONEXISTING_GLYPHS,
            );

            SelectObject(hdc, prev);
            DeleteObject(hfont as HGDIOBJ);
            DeleteDC(hdc);
            drop(font);

            assert!(face_len > 0, "GetTextFaceW failed");
            let face_slice = &face_buf[..(face_len as usize).min(face_buf.len())];
            let nul = face_slice
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(face_slice.len());
            assert_eq!(String::from_utf16_lossy(&face_slice[..nul]), TITLE_FONT_FACE);

            assert_ne!(tm_ok, 0, "GetTextMetricsW failed");
            assert_eq!(tm.tmWeight, 700, "resolved GDI font must have tmWeight == 700");

            assert_ne!(gdi_ret, GDI_ERROR as u32, "GetGlyphIndicesW failed");
            assert_eq!(gdi_ret as usize, units.len());
            for (&unit, &gid) in units.iter().zip(gids.iter()) {
                assert_ne!(
                    gid, 0xFFFF,
                    "GDI missing glyph for UTF-16 code unit 0x{unit:04X}"
                );
            }
        }
    }
}
