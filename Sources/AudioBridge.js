// Runs in the page's own JavaScript world, where the site receives user
// gestures. Web Audio created from an isolated world or from native JS
// evaluation can stay suspended, and ReplayKit returns silence for WKWebView.
(() => {
    if (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(location.hostname)) return;
    if (window.__roomViewerAudioBridge) return;
    window.__roomViewerAudioBridge = true;

    const TARGET_ATTR = 'data-roomviewer-audio-target';
    const STATE_ATTR = 'data-roomviewer-audio';
    const BUS_ATTR = 'data-roomviewer-audio-bus';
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

    async function begin(token, element) {
        if (active) release(active.token);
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

    function release(token) {
        if (!active || active.token !== token) return;
        const {entry, destination, bus} = active;
        active = null;
        try { entry.source.disconnect(destination); } catch {}
        try { bus.srcObject = null; bus.remove(); } catch {}
    }

    // Isolated content worlds cannot call page-world functions directly, so
    // coordinate through shared DOM attributes instead of custom events.
    let handledToken = null;
    let busyToken = null;
    setInterval(() => {
        const element = [...document.querySelectorAll('[' + TARGET_ATTR + ']')].pop();
        const token = element ? element.getAttribute(TARGET_ATTR) : null;
        if (!token) {
            if (active) release(active.token);
            handledToken = null;
            return;
        }
        if (handledToken === token || busyToken === token) return;
        if (active) release(active.token);
        busyToken = token;
        begin(token, element).then(() => {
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
