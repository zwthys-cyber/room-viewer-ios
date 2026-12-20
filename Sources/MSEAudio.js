// Parses fragmented MP4 segments appended to MediaSource and extracts the
// audio track. WebKit's MediaElementAudioSourceNode returns silence for MSE
// streams, so the page records the AAC packets and rebuilds an audio-only
// fragmented MP4 for native capture instead.
(() => {
    const viewOf = bytes => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const typeAt = (bytes, offset) =>
        String.fromCharCode(bytes[offset + 4], bytes[offset + 5], bytes[offset + 6], bytes[offset + 7]);
    const u64 = (view, offset) => view.getUint32(offset) * 4294967296 + view.getUint32(offset + 4);

    function readBoxes(bytes, start, end) {
        const view = viewOf(bytes);
        const boxes = [];
        let offset = start;
        while (offset + 8 <= end) {
            let size = view.getUint32(offset);
            let header = 8;
            if (size === 1) {
                if (offset + 16 > end) break;
                size = u64(view, offset + 8);
                header = 16;
            } else if (size === 0) {
                size = end - offset;
            }
            if (size < header || offset + size > end) break;
            boxes.push({
                type: typeAt(bytes, offset),
                start: offset,
                contentStart: offset + header,
                end: offset + size,
                size
            });
            offset += size;
        }
        return boxes;
    }

    function childBoxes(bytes, box) {
        return readBoxes(bytes, box.contentStart, box.end);
    }

    function findChild(bytes, parent, type) {
        return childBoxes(bytes, parent).find(box => box.type === type) || null;
    }

    function sliceBox(bytes, box) {
        return bytes.subarray(box.start, box.end);
    }

    function concatBytes(parts) {
        let length = 0;
        for (const part of parts) length += part.length;
        const result = new Uint8Array(length);
        let offset = 0;
        for (const part of parts) {
            result.set(part, offset);
            offset += part.length;
        }
        return result;
    }

    function makeBox(type, payload) {
        const size = 8 + payload.length;
        const box = new Uint8Array(size);
        const view = new DataView(box.buffer);
        view.setUint32(0, size);
        for (let i = 0; i < 4; i++) box[4 + i] = type.charCodeAt(i);
        box.set(payload, 8);
        return box;
    }

    function fullBox(type, version, flags, payload) {
        const header = new Uint8Array(4);
        header[0] = version;
        header[1] = (flags >>> 16) & 0xff;
        header[2] = (flags >>> 8) & 0xff;
        header[3] = flags & 0xff;
        return makeBox(type, concatBytes([header, payload]));
    }

    function trackIdOfTrak(bytes, trak) {
        const tkhd = findChild(bytes, trak, 'tkhd');
        if (!tkhd) return 0;
        const view = viewOf(bytes);
        const version = view.getUint8(tkhd.contentStart);
        return view.getUint32(tkhd.contentStart + 4 + (version === 1 ? 16 : 8));
    }

    function parseEsds(bytes, esds) {
        let asc = null;
        const readLength = offset => {
            let length = 0;
            let count = 0;
            let byte = 0;
            do {
                byte = bytes[offset++];
                length = (length << 7) | (byte & 0x7f);
                count++;
            } while ((byte & 0x80) && count < 4 && offset < esds.end);
            return {length, offset};
        };
        const visit = (offset, limit) => {
            while (offset < limit) {
                const tag = bytes[offset++];
                const parsed = readLength(offset);
                offset = parsed.offset;
                const end = Math.min(limit, offset + parsed.length);
                if (tag === 0x05) {
                    asc = bytes.slice(offset, end);
                } else if (tag === 0x03) {
                    let cursor = offset;
                    if (cursor + 3 > end) return;
                    const flags = bytes[cursor + 2];
                    cursor += 3;
                    if (flags & 0x80) cursor += 2;
                    if (flags & 0x40) {
                        if (cursor >= end) return;
                        cursor += 1 + bytes[cursor];
                    }
                    if (flags & 0x20) cursor += 2;
                    if (cursor < end) visit(cursor, end);
                } else if (tag === 0x04) {
                    if (offset + 13 <= end) visit(offset + 13, end);
                }
                offset = end;
            }
        };
        visit(esds.contentStart + 4, esds.end);
        return asc;
    }

    function parseAudioSampleEntry(bytes, stsd) {
        const entries = readBoxes(bytes, stsd.contentStart + 8, stsd.end);
        const entry = entries[0];
        if (!entry) return null;
        const view = viewOf(bytes);
        const version = view.getUint16(entry.contentStart + 8);
        let channels = view.getUint16(entry.contentStart + 16);
        let sampleRate = view.getUint32(entry.contentStart + 24) >>> 16;
        const extra = version === 1 ? 16 : version === 2 ? 36 : 0;
        const childStart = entry.contentStart + 28 + extra;
        let asc = null;
        if (childStart < entry.end) {
            const children = readBoxes(bytes, childStart, entry.end);
            const esds = children.find(box => box.type === 'esds') ||
                children.filter(box => box.type === 'wave').map(box => findChild(bytes, box, 'esds')).find(Boolean);
            if (esds) asc = parseEsds(bytes, esds);
        }
        if (!asc) {
            // Fallback for a plain AAC-LC sample entry without an esds payload.
            const rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                16000, 12000, 11025, 8000, 7350];
            let rateIndex = rates.indexOf(sampleRate);
            if (rateIndex < 0) rateIndex = 3;
            const channelConfig = Math.max(0, Math.min(7, channels));
            asc = new Uint8Array([(2 << 3) | (rateIndex >> 1), ((rateIndex & 1) << 7) | (channelConfig << 3)]);
            if (!sampleRate) sampleRate = 48000;
            if (!channels) channels = 2;
        }
        return {entry, channels, sampleRate, asc};
    }

    function parseInit(bytes) {
        let boxes;
        try { boxes = readBoxes(bytes, 0, bytes.length); } catch { return null; }
        const moov = boxes.find(box => box.type === 'moov');
        if (!moov) return null;
        const children = childBoxes(bytes, moov);
        const view = viewOf(bytes);
        const trex = new Map();
        const mvex = children.find(box => box.type === 'mvex');
        if (mvex) {
            for (const box of childBoxes(bytes, mvex)) {
                if (box.type !== 'trex' || box.contentStart + 24 > box.end) continue;
                const id = view.getUint32(box.contentStart + 4);
                trex.set(id, {
                    desc: view.getUint32(box.contentStart + 8),
                    duration: view.getUint32(box.contentStart + 12),
                    size: view.getUint32(box.contentStart + 16),
                    flags: view.getUint32(box.contentStart + 20)
                });
            }
        }
        let audio = null;
        for (const trak of children.filter(box => box.type === 'trak')) {
            const mdia = findChild(bytes, trak, 'mdia');
            if (!mdia) continue;
            const mdiaChildren = childBoxes(bytes, mdia);
            const hdlr = mdiaChildren.find(box => box.type === 'hdlr');
            if (!hdlr || hdlr.contentStart + 12 > hdlr.end) continue;
            const handler = String.fromCharCode(bytes[hdlr.contentStart + 8], bytes[hdlr.contentStart + 9],
                bytes[hdlr.contentStart + 10], bytes[hdlr.contentStart + 11]);
            if (handler !== 'soun') continue;
            const mdhd = mdiaChildren.find(box => box.type === 'mdhd');
            if (!mdhd) continue;
            const version = view.getUint8(mdhd.contentStart);
            const timescale = view.getUint32(mdhd.contentStart + 4 + (version === 1 ? 16 : 8));
            const minf = mdiaChildren.find(box => box.type === 'minf');
            const stbl = minf && findChild(bytes, minf, 'stbl');
            const stsd = stbl && findChild(bytes, stbl, 'stsd');
            if (!stsd) continue;
            const entry = parseAudioSampleEntry(bytes, stsd);
            if (!entry) continue;
            const trackId = trackIdOfTrak(bytes, trak);
            const defaults = trex.get(trackId) || {desc: 1, duration: 0, size: 0, flags: 0};
            audio = {
                trackId,
                timescale,
                sampleRate: entry.sampleRate,
                channels: entry.channels,
                asc: entry.asc,
                defaults,
                trex
            };
            break;
        }
        if (!audio || !audio.timescale) return null;
        audio.initBytes = rebuildInit(bytes, boxes, moov, children, audio.trackId);
        return audio;
    }

    function rebuildInit(bytes, topBoxes, moov, moovChildren, audioTrackId) {
        const parts = [];
        const ftyp = topBoxes.find(box => box.type === 'ftyp');
        if (ftyp) parts.push(sliceBox(bytes, ftyp));
        const moovParts = [];
        for (const child of moovChildren) {
            if (child.type === 'trak') {
                if (trackIdOfTrak(bytes, child) === audioTrackId) moovParts.push(sliceBox(bytes, child));
            } else if (child.type === 'mvex') {
                const view = viewOf(bytes);
                const inner = [];
                for (const box of childBoxes(bytes, child)) {
                    if (box.type === 'trex') {
                        if (box.contentStart + 8 <= box.end &&
                            view.getUint32(box.contentStart + 4) === audioTrackId) {
                            inner.push(sliceBox(bytes, box));
                        }
                    } else if (box.type !== 'mehd') {
                        inner.push(sliceBox(bytes, box));
                    }
                }
                moovParts.push(makeBox('mvex', concatBytes(inner)));
            } else {
                moovParts.push(sliceBox(bytes, child));
            }
        }
        parts.push(makeBox('moov', concatBytes(moovParts)));
        return concatBytes(parts);
    }

    function parseMoof(bytes, moof, init, timestampOffset, previousEnd) {
        const view = viewOf(bytes);
        const moofStart = moof.start;
        let mfhd = null;
        const samples = [];
        let latestEnd = previousEnd;
        for (const traf of childBoxes(bytes, moof).filter(box => box.type === 'traf')) {
            const children = childBoxes(bytes, traf);
            const tfhd = children.find(box => box.type === 'tfhd');
            if (!tfhd) continue;
            const tfhdFlags = view.getUint32(tfhd.contentStart) & 0xffffff;
            let cursor = tfhd.contentStart + 4;
            if (cursor + 8 > tfhd.end) continue;
            const trackId = view.getUint32(cursor);
            cursor += 4;
            let baseDataOffset = null;
            let defaultDuration = init.defaults.duration;
            let defaultSize = init.defaults.size;
            let defaultFlags = init.defaults.flags;
            if (tfhdFlags & 0x000001) {
                if (cursor + 8 > tfhd.end) continue;
                baseDataOffset = u64(view, cursor);
                cursor += 8;
            }
            if (tfhdFlags & 0x000002) cursor += 4;
            if (tfhdFlags & 0x000008) {
                if (cursor + 4 > tfhd.end) continue;
                defaultDuration = view.getUint32(cursor);
                cursor += 4;
            }
            if (tfhdFlags & 0x000010) {
                if (cursor + 4 > tfhd.end) continue;
                defaultSize = view.getUint32(cursor);
                cursor += 4;
            }
            if (tfhdFlags & 0x000020) {
                if (cursor + 4 > tfhd.end) continue;
                defaultFlags = view.getUint32(cursor);
                cursor += 4;
            }
            if (baseDataOffset === null || baseDataOffset > bytes.length) baseDataOffset = moofStart;
            const tfdt = children.find(box => box.type === 'tfdt');
            let baseTime;
            if (tfdt && tfdt.contentStart + 8 <= tfdt.end) {
                const version = view.getUint8(tfdt.contentStart);
                baseTime = version === 1 ? u64(view, tfdt.contentStart + 4)
                    : view.getUint32(tfdt.contentStart + 4);
            } else {
                baseTime = previousEnd;
            }
            let time = baseTime;
            let dataCursor = null;
            for (const trun of children.filter(box => box.type === 'trun')) {
                if (trun.contentStart + 8 > trun.end) continue;
                const version = view.getUint8(trun.contentStart);
                const flags = view.getUint32(trun.contentStart) & 0xffffff;
                let p = trun.contentStart + 4;
                const count = view.getUint32(p);
                p += 4;
                let firstFlags = null;
                if (flags & 0x000001) {
                    if (p + 4 > trun.end) break;
                    const dataOffset = view.getInt32(p);
                    p += 4;
                    dataCursor = baseDataOffset + dataOffset;
                } else if (dataCursor === null) {
                    dataCursor = baseDataOffset;
                }
                if (flags & 0x000004) {
                    if (p + 4 > trun.end) break;
                    firstFlags = view.getUint32(p);
                    p += 4;
                }
                for (let i = 0; i < count; i++) {
                    let duration = defaultDuration;
                    let size = defaultSize;
                    let sampleFlags = i === 0 && firstFlags !== null ? firstFlags : defaultFlags;
                    let composition = 0;
                    if (flags & 0x000100) {
                        if (p + 4 > trun.end) break;
                        duration = view.getUint32(p);
                        p += 4;
                    }
                    if (flags & 0x000200) {
                        if (p + 4 > trun.end) break;
                        size = view.getUint32(p);
                        p += 4;
                    }
                    if (flags & 0x000400) {
                        if (p + 4 > trun.end) break;
                        sampleFlags = view.getUint32(p);
                        p += 4;
                    }
                    if (flags & 0x000800) {
                        if (p + 4 > trun.end) break;
                        composition = version === 0 ? view.getUint32(p) : view.getInt32(p);
                        p += 4;
                    }
                    const start = dataCursor;
                    dataCursor += size;
                    if (trackId === init.trackId && size > 0 && start >= 0 &&
                        start + size <= bytes.length && duration > 0) {
                        samples.push({
                            pts: time + composition,
                            duration,
                            flags: sampleFlags,
                            data: bytes.slice(start, start + size)
                        });
                        const endTime = time + duration;
                        if (endTime > latestEnd) latestEnd = endTime;
                    }
                    time += duration;
                }
            }
        }
        if (!samples.length) return {samples: null, end: latestEnd};
        const start = samples[0].pts / init.timescale + timestampOffset;
        const last = samples[samples.length - 1];
        const end = (last.pts + last.duration) / init.timescale + timestampOffset;
        return {
            samples: {
                trackId: init.trackId,
                timescale: init.timescale,
                offset: timestampOffset,
                start,
                end,
                samples
            },
            end: latestEnd
        };
    }

    function createParser() {
        let init = null;
        let lastEnd = 0;
        let sequence = 0;

        function appendInternal(bytes, timestampOffset, trimBefore) {
            const result = {init: null, samples: null};
            let boxes;
            try { boxes = readBoxes(bytes, 0, bytes.length); } catch { return result; }
            for (const box of boxes) {
                if (box.type === 'moov') {
                    const parsed = parseInit(bytes);
                    if (parsed) {
                        init = parsed;
                        result.init = parsed;
                        lastEnd = 0;
                    }
                } else if (box.type === 'moof' && init) {
                    const parsed = parseMoof(bytes, box, init, timestampOffset, lastEnd);
                    lastEnd = parsed.end;
                    if (parsed.samples) {
                        parsed.samples.sequence = ++sequence;
                        result.samples = parsed.samples;
                    }
                }
            }
            return result;
        }

        return {
            append(bytes, timestampOffset = 0) {
                return appendInternal(bytes, timestampOffset, -Infinity);
            }
        };
    }

    function buildSegment(record, trimBefore = -Infinity) {
        if (!record || !record.samples.length) return null;
        const offset = record.offset || 0;
        const kept = record.samples.filter(sample =>
            (sample.pts + sample.duration) / record.timescale + offset > trimBefore);
        if (!kept.length) return null;
        const mfhd = fullBox('mfhd', 0, 0, (() => {
            const payload = new Uint8Array(4);
            new DataView(payload.buffer).setUint32(0, record.sequence || 1);
            return payload;
        })());
        const tfhdPayload = new Uint8Array(4);
        new DataView(tfhdPayload.buffer).setUint32(0, record.trackId);
        const tfhd = fullBox('tfhd', 0, 0x020000, tfhdPayload);
        const tfdtPayload = new Uint8Array(8);
        const tfdtView = new DataView(tfdtPayload.buffer);
        const baseTime = kept[0].pts;
        tfdtView.setUint32(0, Math.floor(baseTime / 4294967296));
        tfdtView.setUint32(4, baseTime >>> 0);
        const tfdt = fullBox('tfdt', 1, 0, tfdtPayload);
        const trunPayload = new Uint8Array(8 + kept.length * 12);
        const trunView = new DataView(trunPayload.buffer);
        trunView.setUint32(0, kept.length);
        trunView.setInt32(4, 0);
        let p = 8;
        for (const sample of kept) {
            trunView.setUint32(p, sample.duration);
            trunView.setUint32(p + 4, sample.data.length);
            trunView.setUint32(p + 8, sample.flags >>> 0);
            p += 12;
        }
        const trun = fullBox('trun', 0, 0x000701, trunPayload);
        const traf = makeBox('traf', concatBytes([tfhd, tfdt, trun]));
        const moof = makeBox('moof', concatBytes([mfhd, traf]));
        const data = concatBytes(kept.map(sample => sample.data));
        const mdat = makeBox('mdat', data);
        // trun starts at: moof header 8 + mfhd 24? Recompute offsets instead of
        // relying on box positions: moof content = mfhd + traf(tfhd + tfdt + trun)
        const mfhdLength = 8 + 4 + 4;
        const trafHeader = 8;
        const tfhdLength = 16;
        const tfdtLength = 20;
        const trunHeader = 8;
        const trunDataOffsetPosition = 8 + mfhdLength + trafHeader + tfhdLength + tfdtLength + trunHeader + 8;
        const moofView = new DataView(moof.buffer, moof.byteOffset, moof.byteLength);
        moofView.setInt32(trunDataOffsetPosition, moof.length + 8);
        return concatBytes([moof, mdat]);
    }

    const api = {createParser, buildSegment};
    if (typeof window !== 'undefined') window.__roomViewerMSEAudio = api;
    if (typeof module !== 'undefined' && module.exports) module.exports = api;
})();
