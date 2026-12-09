import Foundation

/// Annex B byte streams (start-code delimited NAL units), as AVI stores
/// H.264 and HEVC, and their conversion to the length-prefixed form the
/// system decoders take.
enum AnnexB {

    static func looksLikeAnnexB(_ bytes: [UInt8]) -> Bool {
        bytes.starts(with: [0, 0, 1]) || bytes.starts(with: [0, 0, 0, 1])
    }

    /// NAL units without their start codes.
    static func nalUnits(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = []
        var start: Int?
        var index = 0
        let count = bytes.count
        while index + 2 < count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                if let start {
                    var end = index
                    while end > start, bytes[end - 1] == 0 { end -= 1 }
                    if end > start { units.append(bytes[start..<end]) }
                }
                index += 3
                start = index
            } else {
                index += 1
            }
        }
        if let start, start < count { units.append(bytes[start..<count]) }
        return units
    }

    /// The same NAL units, each behind a 4-byte big-endian length.
    static func lengthPrefixed(_ units: [ArraySlice<UInt8>]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            let length = UInt32(unit.count)
            output += [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
            output += unit
        }
        return output
    }

    /// NAL units of a length-prefixed sample.
    static func lengthPrefixedUnits(_ bytes: [UInt8], lengthSize: Int = 4) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = []
        var offset = 0
        while offset + lengthSize <= bytes.count {
            var length = 0
            for index in 0..<lengthSize { length = length << 8 | Int(bytes[offset + index]) }
            offset += lengthSize
            guard length > 0, offset + length <= bytes.count else { break }
            units.append(bytes[offset..<(offset + length)])
            offset += length
        }
        return units
    }

    /// Drops emulation-prevention bytes (`00 00 03`) so headers can be
    /// read bit by bit.
    static func unescaped(_ unit: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(unit.count)
        var zeros = 0
        for byte in unit {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0
            output.append(byte)
        }
        return output
    }
}

// MARK: - H.264

enum H264 {

    struct SPS {
        var id = 0
        var log2MaxFrameNum = 4
        var pocType = 0
        var log2MaxPocLsb = 4
        var frameMbsOnly = true
        var separateColourPlane = false
    }

    struct PPS {
        var id = 0
        var spsID = 0
        var bottomFieldPicOrderPresent = false
    }

    struct SliceHeader {
        var isIDR: Bool
        var isReference: Bool
        var ppsID: Int
        var pocLsb: Int
        var fieldPic: Bool
    }

    /// An `avcC` payload from Annex B parameter sets.
    static func avcC(sps: [ArraySlice<UInt8>], pps: [ArraySlice<UInt8>]) -> [UInt8]? {
        guard let first = sps.first, first.count >= 4 else { return nil }
        let base = first.startIndex
        var output: [UInt8] = [1, first[base + 1], first[base + 2], first[base + 3], 0xFF, 0xE0 | UInt8(min(sps.count, 31))]
        for unit in sps.prefix(31) { output += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit }
        output.append(UInt8(min(pps.count, 255)))
        for unit in pps.prefix(255) { output += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit }
        return output
    }

    static func parseSPS(_ unit: ArraySlice<UInt8>) -> SPS? {
        var r = BitReader(AnnexB.unescaped(unit.dropFirst()))
        var sps = SPS()
        let profile = r.bits(8)
        r.skip(16)
        sps.id = r.ue()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            let chromaFormat = r.ue()
            if chromaFormat == 3 { sps.separateColourPlane = r.bit() == 1 }
            _ = r.ue(); _ = r.ue()                       // bit depths
            r.skip(1)                                    // qpprime_y_zero_transform_bypass
            if r.bit() == 1 {                            // seq_scaling_matrix_present
                for list in 0..<(chromaFormat == 3 ? 12 : 8) where r.bit() == 1 {
                    let size = list < 6 ? 16 : 64
                    var last = 8, next = 8
                    for _ in 0..<size where next != 0 {
                        next = (last + r.se() + 256) % 256
                        if next != 0 { last = next }
                    }
                }
            }
        }
        sps.log2MaxFrameNum = r.ue() + 4
        sps.pocType = r.ue()
        if sps.pocType == 0 {
            sps.log2MaxPocLsb = r.ue() + 4
        } else if sps.pocType == 1 {
            r.skip(1)
            _ = r.se(); _ = r.se()
            let cycle = r.ue()
            guard cycle < 256 else { return nil }
            for _ in 0..<cycle { _ = r.se() }
        }
        _ = r.ue()                                       // max_num_ref_frames
        r.skip(1)                                        // gaps_in_frame_num_allowed
        _ = r.ue(); _ = r.ue()                           // picture size in macroblocks
        sps.frameMbsOnly = r.bit() == 1
        guard !r.overrun, sps.log2MaxFrameNum <= 16, sps.log2MaxPocLsb <= 16 else { return nil }
        return sps
    }

    static func parsePPS(_ unit: ArraySlice<UInt8>) -> PPS? {
        var r = BitReader(AnnexB.unescaped(unit.dropFirst()))
        var pps = PPS()
        pps.id = r.ue()
        pps.spsID = r.ue()
        r.skip(1)                                        // entropy_coding_mode
        pps.bottomFieldPicOrderPresent = r.bit() == 1
        return r.overrun ? nil : pps
    }

    static func parseSlice(_ unit: ArraySlice<UInt8>, sps: [Int: SPS], pps: [Int: PPS]) -> SliceHeader? {
        guard let first = unit.first else { return nil }
        let type = Int(first & 0x1F)
        guard type == 1 || type == 5 else { return nil }
        var r = BitReader(AnnexB.unescaped(unit.dropFirst().prefix(64)))
        _ = r.ue()                                       // first_mb_in_slice
        _ = r.ue()                                       // slice_type
        let ppsID = r.ue()
        guard let p = pps[ppsID], let s = sps[p.spsID] else { return nil }
        if s.separateColourPlane { r.skip(2) }
        r.skip(s.log2MaxFrameNum)
        var fieldPic = false
        if !s.frameMbsOnly {
            fieldPic = r.bit() == 1
            if fieldPic { r.skip(1) }
        }
        if type == 5 { _ = r.ue() }                      // idr_pic_id
        var pocLsb = 0
        if s.pocType == 0 { pocLsb = r.bits(s.log2MaxPocLsb) }
        guard !r.overrun else { return nil }
        return SliceHeader(isIDR: type == 5, isReference: first & 0x60 != 0, ppsID: ppsID, pocLsb: pocLsb, fieldPic: fieldPic)
    }

    /// Display order for H.264 streams stored without presentation
    /// timestamps (AVI). Tracks picture order counts (spec 8.2.1.1) and
    /// turns them into frame slots relative to the last IDR picture.
    struct DisplayOrder {
        private var sps: [Int: SPS] = [:]
        private var pps: [Int: PPS] = [:]
        private var prevPocMsb = 0
        private var prevPocLsb = 0
        /// Decode slot and POC where the current sequence started.
        private var baseSlot: Int64?
        private var basePoc = 0

        mutating func reset() {
            baseSlot = nil
            prevPocMsb = 0
            prevPocLsb = 0
        }

        mutating func learn(parameterSets units: [ArraySlice<UInt8>]) {
            for unit in units {
                guard let first = unit.first else { continue }
                switch first & 0x1F {
                case 7: if let s = parseSPS(unit) { sps[s.id] = s }
                case 8: if let p = parsePPS(unit) { pps[p.id] = p }
                default: break
                }
            }
        }

        /// The display slot of the frame decoded at `slot`, or `slot` itself
        /// when the stream doesn't reorder or can't be parsed.
        mutating func displaySlot(forFrame units: [ArraySlice<UInt8>], decodeSlot slot: Int64) -> Int64 {
            learn(parameterSets: units)
            guard let unit = units.first(where: { ($0.first ?? 0) & 0x1F == 1 || ($0.first ?? 0) & 0x1F == 5 }),
                  let slice = parseSlice(unit, sps: sps, pps: pps),
                  let p = pps[slice.ppsID], let s = sps[p.spsID], s.pocType == 0 else { return slot }
            if slice.isIDR {
                prevPocMsb = 0
                prevPocLsb = 0
            }
            let maxLsb = 1 << s.log2MaxPocLsb
            var msb = prevPocMsb
            if slice.pocLsb < prevPocLsb && prevPocLsb - slice.pocLsb >= maxLsb / 2 {
                msb += maxLsb
            } else if slice.pocLsb > prevPocLsb && slice.pocLsb - prevPocLsb > maxLsb / 2 {
                msb -= maxLsb
            }
            let poc = msb + slice.pocLsb
            if slice.isReference {
                prevPocMsb = msb
                prevPocLsb = slice.pocLsb
            }
            if slice.isIDR || baseSlot == nil {
                baseSlot = slot
                basePoc = poc
            }
            // Frames step the POC by two; field pictures by one.
            let step = slice.fieldPic ? 1 : 2
            return baseSlot! + Int64((poc - basePoc) / step)
        }
    }
}

// MARK: - HEVC

enum HEVC {

    /// An `hvcC` payload from Annex B VPS, SPS and PPS units. The profile
    /// fields are copied from the SPS; decoders read the arrays.
    static func hvcC(vps: [ArraySlice<UInt8>], sps: [ArraySlice<UInt8>], pps: [ArraySlice<UInt8>]) -> [UInt8]? {
        guard let first = sps.first else { return nil }
        let spsBits = AnnexB.unescaped(first)
        // NAL header (2) + one byte of VPS id / sub-layers, then 12 bytes of
        // general profile_tier_level.
        guard spsBits.count >= 15 else { return nil }
        let profile = Array(spsBits[3..<15])
        var output: [UInt8] = [1]
        output += profile[0..<1]                         // profile space, tier, profile idc
        output += profile[1..<5]                         // compatibility flags
        output += profile[5..<11]                        // constraint flags
        output.append(profile[11])                       // level
        output += [0xF0, 0x00, 0xFC, 0xFD, 0xF8, 0xF8, 0x00, 0x00, 0x0F]
        let arrays = [(UInt8(32), vps), (UInt8(33), sps), (UInt8(34), pps)].filter { !$0.1.isEmpty }
        output.append(UInt8(arrays.count))
        for (type, units) in arrays {
            output += [0x80 | type, UInt8(units.count >> 8), UInt8(units.count & 0xFF)]
            for unit in units { output += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit }
        }
        return output
    }
}

// MARK: - MPEG-4 Part 2

enum MPEG4Visual {

    /// The VOS/VO/VOL headers in front of a frame's first VOP, when the
    /// frame carries them (AVI files often keep them out of `strf`).
    static func config(fromFrame frame: [UInt8]) -> [UInt8]? {
        guard let vop = startCodes(frame).first(where: { frame[$0 + 3] == 0xB6 }), vop > 0 else { return nil }
        let header = Array(frame[..<vop])
        return startCodes(header).contains { (0x20...0x2F).contains(header[$0 + 3]) } ? header : nil
    }

    /// True when the frame's first VOP is intra-coded.
    static func startsWithIntraVOP(_ frame: [UInt8]) -> Bool {
        guard let vop = startCodes(frame).first(where: { frame[$0 + 3] == 0xB6 }), vop + 4 < frame.count else { return false }
        return frame[vop + 4] >> 6 == 0
    }

    /// "Simple" or "Advanced Simple", from the VOS profile byte or else
    /// the VOL's object type. macOS decodes only Simple Profile.
    static func profileName(config: [UInt8]) -> String? {
        let codes = startCodes(config)
        if let vos = codes.first(where: { config[$0 + 3] == 0xB0 }), vos + 4 < config.count {
            switch config[vos + 4] {
            case 0x01...0x08: return "Simple"
            case 0xF0...0xF7: return "Advanced Simple"
            default: break
            }
        }
        if let vol = codes.first(where: { (0x20...0x2F).contains(config[$0 + 3]) }), vol + 5 < config.count {
            let type = (config[vol + 4] & 0x7F) << 1 | config[vol + 5] >> 7
            if type == 0x01 { return "Simple" }
            if type == 0x11 { return "Advanced Simple" }
        }
        return nil
    }

    static func startCodes(_ bytes: [UInt8]) -> [Int] {
        var codes: [Int] = []
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                codes.append(index)
                index += 3
            } else {
                index += 1
            }
        }
        return codes
    }
}
