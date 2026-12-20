// Runs in the page's own JavaScript world, where the site receives user
// gestures. WebKit's MediaElementAudioSourceNode returns silence for HLS/MSE
// streams, so MSE audio packets are collected and forwarded to the native
// recorder as an audio-only fragmented MP4. Web Audio remains as a fallback.
(() => {
    const siteHost = location.hostname;
    const fixture = location.protocol === 'about:' || (location.protocol === 'https:' && !siteHost);
    if (!fixture && (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(siteHost))) return;
    if (window.__roomViewerAudioBridge) return;
    window.__roomViewerAudioBridge = true;

    const TARGET_ATTR = 'data-roomviewer-audio-target';
    const STATE_ATTR = 'data-roomviewer-audio';
    const BUS_ATTR = 'data-roomviewer-audio-bus';
    const MSE_TARGET_ATTR = 'data-roomviewer-mse-target';
    const MSE_STATE_ATTR = 'data-roomviewer-mse-state';
    const MSE_START_ATTR = 'data-roomviewer-mse-start';
    const MSE_DONE_ATTR = 'data-roomviewer-mse-done';
    let context = null;
    let active = null;
    const sources = new Map();

    function getContext() {
        if (!context) context = new (window.AudioContext || window.webkitAudioContext)();
        return context;
    }

    function unlock() {
        try {
            const ctx = getContext();
            if (ctx.state !== 'running') ctx.resume().catch(() => {});
        } catch {}
    }
    for (const name of ['pointerdown', 'touchstart', 'keydown', 'click']) {
        window.addEventListener(name, unlock, {capture: true, passive: true});
    }

    function publish(token, result) {
        document.documentElement.setAttribute(STATE_ATTR, token + '|' + result);
    }

    function sleep(ms) {
        return new Promise(resolve => setTimeout(resolve, ms));
    }

    function bytesToBase64(bytes) {
        let binary = '';
        const chunk = 0x8000;
        for (let i = 0; i < bytes.length; i += chunk) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
        }
        return btoa(binary);
    }

    async function postAudio(id, bytes) {
        const handler = window.webkit?.messageHandlers?.roomAudio;
        if (!handler) throw new Error('missing audio handler');
        const chunk = 96 * 1024;
        for (let i = 0; i < bytes.length; i += chunk) {
            const reply = handler.postMessage({
                id,
                event: 'chunk',
                data: bytesToBase64(bytes.subarray(i, i + chunk))
            });
            if (reply && typeof reply.then === 'function') await reply;
        }
    }

    // ---- MSE audio collection -------------------------------------------

    const mseStateList = [];
    const mseStates = new WeakMap();
    let mseSequence = 0;
    let msePending = null;
    let mseSession = null;

    function hex(bytes) {
        let value = '';
        for (const byte of bytes) value += byte.toString(16).padStart(2, '0');
        return value;
    }

    function configKey(init) {
        return [init.trackId, init.timescale, init.sampleRate, init.channels, hex(init.asc)].join(':');
    }

    function stateFor(sourceBuffer) {
        let state = mseStates.get(sourceBuffer);
        if (!state) {
            state = {
                parser: window.__roomViewerMSEAudio.createParser(),
                init: null,
                key: '',
                records: [],
                totalBytes: 0,
                latestEnd: -Infinity,
                lastSeen: 0
            };
            mseStates.set(sourceBuffer, state);
            mseStateList.push(state);
        }
        return state;
    }

    function pruneMSE(state) {
        while (state.records.length) {
            const first = state.records[0];
            if (state.latestEnd - first.end > 120 || state.totalBytes > 8 * 1024 * 1024) {
                state.totalBytes -= first.bytes;
                state.records.shift();
            } else {
                break;
            }
        }
    }

    function appendMSE(sourceBuffer, data) {
        if (!window.__roomViewerMSEAudio) return;
        let bytes;
        if (data instanceof ArrayBuffer) {
            bytes = new Uint8Array(data);
        } else if (ArrayBuffer.isView(data)) {
            bytes = new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
        } else {
            return;
        }
        const state = stateFor(sourceBuffer);
        const offset = Number(sourceBuffer.timestampOffset) || 0;
        const parsed = state.parser.append(bytes, offset);
        if (parsed.init) {
            const key = configKey(parsed.init);
            if (state.key && state.key !== key) {
                state.records = [];
                state.totalBytes = 0;
                state.latestEnd = -Infinity;
            }
            state.key = key;
            state.init = parsed.init;
        }
        if (parsed.samples) {
            let bytesUsed = 0;
            for (const sample of parsed.samples.samples) bytesUsed += sample.data.length + 16;
            const record = {seq: mseSequence++, bytes: bytesUsed, ...parsed.samples};
            state.records.push(record);
            state.totalBytes += bytesUsed;
            if (record.end > state.latestEnd) state.latestEnd = record.end;
            state.lastSeen = performance.now();
            pruneMSE(state);
        }
    }

    function patchSourceBuffer(proto) {
        if (!proto || typeof proto.appendBuffer !== 'function' || proto.__roomViewerPatched) return;
        Object.defineProperty(proto, '__roomViewerPatched', {value: true, configurable: true});
        const original = proto.appendBuffer;
        proto.appendBuffer = function (data) {
            try { appendMSE(this, data); } catch {}
            return original.apply(this, arguments);
        };
    }
    patchSourceBuffer(window.SourceBuffer && window.SourceBuffer.prototype);
    patchSourceBuffer(window.WebKitSourceBuffer && window.WebKitSourceBuffer.prototype);
    patchSourceBuffer(window.ManagedSourceBuffer && window.ManagedSourceBuffer.prototype);

    function audioStateFor(video) {
        let best = null;
        for (const state of mseStateList) {
            if (!state.init || !state.records.length) continue;
            if (state.latestEnd < video.currentTime - 3) continue;
            if (!best || state.lastSeen > best.lastSeen ||
                (state.lastSeen === best.lastSeen && state.latestEnd > best.latestEnd)) {
                best = state;
            }
        }
        if (best) return best;
        for (const state of mseStateList) {
            if (!state.init || !state.records.length) continue;
            if (performance.now() - state.lastSeen > 10000) continue;
            if (!best || state.lastSeen > best.lastSeen) best = state;
        }
        return best;
    }

    function publishMSE(attribute, value) {
        document.documentElement.setAttribute(attribute, value);
    }

    function finalizeMSE(session) {
        if (session.finalized) return;
        session.finalized = true;
        if (mseSession === session) mseSession = null;
        publishMSE(MSE_DONE_ATTR, session.id);
    }

    function stopMSE(session) {
        session.active = false;
        session.stopRequested = true;
        if (!session.pumping) finalizeMSE(session);
    }

    async function pumpMSE(session) {
        if (session.pumping || !session.active) {
            if (session.stopRequested && !session.pumping) finalizeMSE(session);
            return;
        }
        session.pumping = true;
        try {
            if (!window.webkit?.messageHandlers?.roomAudio) throw new Error('missing audio handler');
            if (!session.initSent) {
                await postAudio(session.id, session.state.init.initBytes);
                session.initSent = true;
            }
            while (session.active) {
                const records = session.state.records.slice();
                let processed = false;
                for (const record of records) {
                    if (record.seq < session.nextSeq) continue;
                    session.nextSeq = record.seq + 1;
                    processed = true;
                    if (record.end <= session.t0) continue;
                    const segment = window.__roomViewerMSEAudio.buildSegment(record, session.t0);
                    if (segment) await postAudio(session.id, segment);
                    if (!session.active) break;
                }
                if (!processed || !session.active) break;
            }
        } catch {
            // Native falls back to reporting a missing audio track.
        } finally {
            session.pumping = false;
            if (session.stopRequested || !session.active) finalizeMSE(session);
        }
    }

    function tickMSE() {
        const element = [...document.querySelectorAll('[' + MSE_TARGET_ATTR + ']')].pop();
        const id = element ? element.getAttribute(MSE_TARGET_ATTR) : null;
        if (!id) {
            msePending = null;
            if (mseSession) stopMSE(mseSession);
            return;
        }
        if (mseSession && mseSession.id !== id) stopMSE(mseSession);
        if (msePending && msePending.id !== id) msePending = null;

        if (mseSession && mseSession.id === id) {
            if (mseSession.active && !mseSession.pumping) {
                const hasNew = !mseSession.initSent ||
                    mseSession.state.records.some(record => record.seq >= mseSession.nextSeq);
                if (hasNew) pumpMSE(mseSession);
            }
            return;
        }

        if (!msePending) {
            const state = audioStateFor(element);
            if (!state) return;
            msePending = {id, state, video: element};
            publishMSE(MSE_STATE_ATTR, id + '|ready');
        }

        const startValue = document.documentElement.getAttribute(MSE_START_ATTR) || '';
        const sep = startValue.indexOf('|');
        if (sep <= 0 || startValue.slice(0, sep) !== id) return;
        const t0 = Number(startValue.slice(sep + 1));
        if (!Number.isFinite(t0)) return;
        const session = {
            id,
            state: msePending.state,
            t0,
            nextSeq: 0,
            initSent: false,
            active: true,
            pumping: false,
            stopRequested: false,
            finalized: false
        };
        msePending = null;
        mseSession = session;
        publishMSE(MSE_STATE_ATTR, id + '|streaming');
        pumpMSE(session);
    }

    // ---- Web Audio fallback (non-MSE elements) --------------------------

    // WebKit outputs silence from a MediaElementAudioSourceNode unless a
    // cross-origin element was loaded in CORS mode. Check first, because
    // reloading without CORS support would break playback.
    async function makeCorsClean(element) {
        const raw = element.currentSrc || element.src || '';
        if (!/^https?:/i.test(raw)) return;
        let url;
        try {
            url = new URL(raw, location.href);
        } catch {
            return;
        }
        if (url.origin === location.origin) return;
        if (element.crossOrigin === 'anonymous' || element.crossOrigin === 'use-credentials') return;
        try {
            const response = await fetch(url.href, {mode: 'cors', credentials: 'omit'});
            if (!response.ok) throw new Error('CORS');
        } catch {
            throw new Error('cors');
        }
        const position = element.currentTime;
        const duration = element.duration;
        const wasPlaying = !element.paused;
        element.crossOrigin = 'anonymous';
        if (element.src) element.load();
        if (Number.isFinite(position) && position > 0 && Number.isFinite(duration) && duration > 0) {
            element.addEventListener('loadedmetadata', () => {
                try { element.currentTime = Math.min(position, element.duration); } catch {}
            }, {once: true});
        }
        if (wasPlaying) {
            try { await element.play(); } catch {}
        }
        const deadline = performance.now() + 6000;
        while (performance.now() < deadline && element.readyState < 2) await sleep(50);
    }

    async function beginWebAudio(token, element) {
        if (active) releaseWebAudio(active.token);
        await makeCorsClean(element);
        const ctx = getContext();
        if (ctx.state !== 'running') {
            try { await Promise.race([ctx.resume(), sleep(1500)]); } catch {}
        }
        if (ctx.state !== 'running') throw new Error('suspended');
        if (element.paused) {
            try { await element.play(); } catch {}
        }
        if (!element.isConnected) throw new Error('target');
        let entry = sources.get(element);
        if (!entry) {
            let source;
            try {
                source = ctx.createMediaElementSource(element);
            } catch {
                throw new Error('source');
            }
            source.connect(ctx.destination);
            entry = {source};
            sources.set(element, entry);
        }
        const destination = ctx.createMediaStreamDestination();
        entry.source.connect(destination);
        const bus = document.createElement('audio');
        bus.setAttribute(BUS_ATTR, token);
        bus.srcObject = destination.stream;
        bus.hidden = true;
        (document.body || document.documentElement).append(bus);
        active = {token, element, entry, destination, bus};
    }

    function releaseWebAudio(token) {
        if (!active || active.token !== token) return;
        const {entry, destination, bus} = active;
        active = null;
        try { entry.source.disconnect(destination); } catch {}
        try { bus.srcObject = null; bus.remove(); } catch {}
    }

    let handledToken = null;
    let busyToken = null;

    setInterval(() => {
        try { tickMSE(); } catch {}

        const element = [...document.querySelectorAll('[' + TARGET_ATTR + ']')].pop();
        const token = element ? element.getAttribute(TARGET_ATTR) : null;
        if (!token) {
            if (active) releaseWebAudio(active.token);
            handledToken = null;
            return;
        }
        if (handledToken === token || busyToken === token) return;
        if (active) releaseWebAudio(active.token);
        busyToken = token;
        beginWebAudio(token, element).then(() => {
            busyToken = null;
            handledToken = token;
            publish(token, 'ok');
        }, error => {
            busyToken = null;
            handledToken = token;
            publish(token, 'error:' + (error && error.message ? error.message : 'unknown'));
        });
    }, 50);
})();
