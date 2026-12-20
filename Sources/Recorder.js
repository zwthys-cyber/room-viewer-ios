// This script runs in the app's isolated WKContentWorld, in the main frame only.
(() => {
    const siteHost = location.hostname;
    const fixture = location.protocol === 'about:' || (location.protocol === 'https:' && !siteHost);
    if (!fixture && (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(siteHost))) return;
    const bridge = window.webkit.messageHandlers.videoRecording;
    const TARGET_ATTR = 'data-roomviewer-audio-target';
    const STATE_ATTR = 'data-roomviewer-audio';
    const BUS_ATTR = 'data-roomviewer-audio-bus';
    const MSE_TARGET_ATTR = 'data-roomviewer-mse-target';
    const MSE_STATE_ATTR = 'data-roomviewer-mse-state';
    const MSE_START_ATTR = 'data-roomviewer-mse-start';
    const MSE_DONE_ATTR = 'data-roomviewer-mse-done';
    let current = null;
    let expanded = null;
    let quarterTurns = 0;

    function visibleArea(video) {
        const rect = video.getBoundingClientRect();
        const width = Math.min(rect.right, innerWidth) - Math.max(rect.left, 0);
        const height = Math.min(rect.bottom, innerHeight) - Math.max(rect.top, 0);
        const style = getComputedStyle(video);
        if (style.visibility !== 'visible' || Number(style.opacity) === 0) return 0;
        return Math.max(0, width) * Math.max(0, height);
    }

    function readChunk(blob) {
        return new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result.split(',')[1]);
            reader.onerror = () => reject(reader.error);
            reader.readAsDataURL(blob);
        });
    }

    function playingVideo() {
        if (expanded?.video.isConnected && !expanded.video.paused) return expanded.video;
        return [...document.querySelectorAll('video')]
            .filter(v => !v.paused && !v.ended && v.readyState >= 2 && v.videoWidth && visibleArea(v))
            .sort((a, b) => visibleArea(b) - visibleArea(a))[0];
    }

    function frameSize(video, turns) {
        const width = video.videoWidth;
        const height = video.videoHeight;
        return turns % 2 ? [height, width] : [width, height];
    }

    function paintFrame(context, video, turns) {
        const {width, height} = context.canvas;
        const [sourceWidth, sourceHeight] = frameSize(video, turns);
        if (!sourceWidth || !sourceHeight || video.readyState < 2) return;
        const scale = Math.min(width / sourceWidth, height / sourceHeight);
        context.setTransform(1, 0, 0, 1, 0, 0);
        context.fillStyle = 'black';
        context.fillRect(0, 0, width, height);
        context.translate(width / 2, height / 2);
        context.rotate(turns * Math.PI / 2);
        const w = video.videoWidth * scale;
        const h = video.videoHeight * scale;
        context.drawImage(video, -w / 2, -h / 2, w, h);
    }

    // Mirror the live frames outside the site's clipping and transform hierarchy.
    // Keep the original video in its own player so its layout, controls and audio survive.
    function setExpanded(expand) {
        if (expanded) {
            cancelAnimationFrame(expanded.frameID);
            expanded.canvas.remove();
            expanded = null;
        }
        if (!expand) return true;
        const video = current?.video || playingVideo();
        if (!video?.isConnected || !video.videoWidth) return false;
        const canvas = document.createElement('canvas');
        canvas.style.cssText = [
            'position:fixed', 'inset:0', 'width:100%', 'height:100%', 'max-width:none',
            'max-height:none', 'margin:0', 'padding:0', 'border:0', 'display:block',
            'transform:none', 'z-index:2147483647', 'background:black', 'object-fit:contain'
        ].map(rule => rule + ' !important').join(';');
        const context = canvas.getContext('2d', {alpha: false});
        if (!context) return false;
        document.documentElement.append(canvas);
        if (canvas.showPopover) {
            canvas.popover = 'manual';
            canvas.showPopover();
        }
        const state = {canvas, video, lastTime: -1, lastUpdate: performance.now()};
        expanded = state;
        function render() {
            if (expanded !== state) return;
            const [w, h] = frameSize(video, quarterTurns);
            if (w && h && (canvas.width !== w || canvas.height !== h)) {
                canvas.width = w;
                canvas.height = h;
                state.lastTime = -1;
            }
            if (video.readyState >= 2 && state.lastTime !== video.currentTime) {
                try {
                    paintFrame(context, video, quarterTurns);
                    state.lastTime = video.currentTime;
                    state.lastUpdate = performance.now();
                } catch {
                    // The player can temporarily have no decoded frame while switching quality.
                }
            }
            if (!video.isConnected || (!document.hidden && performance.now() - state.lastUpdate > 5000)) {
                setExpanded(false);
                bridge.postMessage({event: 'previewStalled'}).catch(() => {});
                return;
            }
            state.frameID = requestAnimationFrame(render);
        }
        render();
        return true;
    }

    function rotate() {
        if (current) return false;
        quarterTurns = (quarterTurns + 1) % 4;
        if (expanded) expanded.lastTime = -1;
        return true;
    }

    function resumeAfterBackground() {
        if (expanded) {
            expanded.lastUpdate = performance.now();
            expanded.lastTime = -1;
        }
        const video = expanded?.video || playingVideo();
        if (video?.isConnected && video.paused && !video.ended && video.readyState >= 2) {
            video.play().catch(() => {});
        }
    }

    function enterPictureInPicture() {
        const video = expanded?.video || playingVideo();
        if (!video) return false;
        if (expanded) setExpanded(false);
        try {
            if (typeof video.webkitSetPresentationMode === 'function') {
                video.webkitSetPresentationMode('picture-in-picture');
                return true;
            }
            if (typeof video.requestPictureInPicture === 'function') {
                video.requestPictureInPicture().catch(() => {});
                return true;
            }
        } catch {}
        return false;
    }

    document.addEventListener('visibilitychange', () => {
        if (expanded) {
            expanded.lastUpdate = performance.now();
            expanded.lastTime = -1;
        }
        if (!document.hidden) resumeAfterBackground();
    });

    function audioElement(video) {
        const playing = el => {
            if (!el || el.paused || el.ended || el.muted || el.volume <= 0) return false;
            if (el.readyState >= 2) return true;
            return !!el.srcObject?.getAudioTracks?.().some(t => t.readyState === 'live' && t.enabled);
        };
        const stream = video?.srcObject;
        const hasAudio = !stream?.getAudioTracks ||
            stream.getAudioTracks().some(t => t.readyState === 'live' && t.enabled);
        // Some players render the room's audio and video in separate elements.
        const audible = [...document.querySelectorAll('audio, video')].filter(el => el !== video && playing(el));
        const separate = audible.sort((a, b) => visibleArea(b) - visibleArea(a))[0] || null;
        if (playing(video) && hasAudio) {
            const videoAudio = video.audioTracks ? video.audioTracks.length > 0 : true;
            if (videoAudio || !separate) return video;
        }
        return separate;
    }

    function waitForAudioBridge(token, timeout) {
        return new Promise(resolve => {
            const deadline = performance.now() + timeout;
            function check() {
                const value = document.documentElement.getAttribute(STATE_ATTR) || '';
                const sep = value.indexOf('|');
                if (sep > 0 && value.slice(0, sep) === token) {
                    resolve(value.slice(sep + 1));
                    return;
                }
                if (performance.now() >= deadline) {
                    resolve('timeout');
                    return;
                }
                setTimeout(check, 50);
            }
            check();
        });
    }

    async function addBridgeAudio(media, stream, id) {
        const token = id.replace(/[^a-z0-9]/gi, '') + Date.now().toString(36);
        media.setAttribute(TARGET_ATTR, token);
        document.documentElement.setAttribute(STATE_ATTR, '');
        const result = await waitForAudioBridge(token, 8000);
        const release = () => media.removeAttribute(TARGET_ATTR);
        if (result !== 'ok') {
            release();
            const reason = result.startsWith('error:') ? result.slice(6) : result;
            if (reason === 'cors') throw new Error('直播源未允许跨域取音，无法录制原声。');
            if (reason === 'suspended') throw new Error('请先在播放器中点击画面并打开声音，再开始录制。');
            if (reason === 'playback' || reason === 'target' || reason === 'source') {
                throw new Error('播放器画面已变化，请等播放稳定后重试。');
            }
            throw new Error('无法获取直播原声，可关闭「录制原声」后重试。');
        }
        const bus = [...document.querySelectorAll('[' + BUS_ATTR + ']')]
            .find(el => el.getAttribute(BUS_ATTR) === token);
        const track = bus?.srcObject?.getAudioTracks?.().find(t => t.readyState === 'live');
        if (!track) {
            release();
            throw new Error('无法获取直播原声，可关闭「录制原声」后重试。');
        }
        stream.addTrack(track.clone());
        return release;
    }

    function tryDirectAudio(media, stream) {
        const input = media.srcObject?.getAudioTracks?.().find(t => t.readyState === 'live' && t.enabled);
        if (input) {
            // Only the clone belongs to this recording. The player retains the original.
            stream.addTrack(input.clone());
            return true;
        }
        if (typeof media.captureStream === 'function') {
            let captured = null;
            try { captured = media.captureStream(); } catch {}
            if (captured) {
                const track = captured.getAudioTracks().find(t => t.readyState === 'live' && t.enabled);
                captured.getTracks().filter(t => t !== track).forEach(t => t.stop());
                if (track) {
                    stream.addTrack(track);
                    return true;
                }
            }
        }
        return false;
    }

    function waitForStateAttribute(attribute, id, timeout) {
        return new Promise(resolve => {
            const deadline = performance.now() + timeout;
            function check() {
                const value = document.documentElement.getAttribute(attribute) || '';
                if (value === id) {
                    resolve('done');
                    return;
                }
                const sep = value.indexOf('|');
                if (sep > 0 && value.slice(0, sep) === id) {
                    resolve(value.slice(sep + 1));
                    return;
                }
                if (performance.now() >= deadline) {
                    resolve('');
                    return;
                }
                setTimeout(check, 50);
            }
            check();
        });
    }

    async function prepareMSEAudio(video, id) {
        video.setAttribute(MSE_TARGET_ATTR, id);
        const state = await waitForStateAttribute(MSE_STATE_ATTR, id, 2000);
        if (state !== 'ready' && state !== 'streaming') {
            video.removeAttribute(MSE_TARGET_ATTR);
            return null;
        }
        return {
            start(t0) {
                document.documentElement.setAttribute(MSE_START_ATTR, id + '|' + String(t0));
            },
            stop() {
                video.removeAttribute(MSE_TARGET_ATTR);
                return waitForStateAttribute(MSE_DONE_ATTR, id, 2500);
            },
            cancel() {
                video.removeAttribute(MSE_TARGET_ATTR);
            }
        };
    }

    async function addPlayerAudio(media, stream, id) {
        if (tryDirectAudio(media, stream)) return;
        // The page-world bridge owns the AudioContext so WebKit lets it run
        // after a real player gesture instead of suspending an isolated world.
        return addBridgeAudio(media, stream, id);
    }

    async function start(id, includeAudio, target, maxFps = 0) {
        if (current) return '录制正在进行中。';
        const video = playingVideo();
        if (!video) return '请先在直播间内播放视频，再开始录制。';
        if (Math.min(video.videoWidth, video.videoHeight) < target) return '请等待播放器切换到目标分辨率。';
        const audio = includeAudio ? audioElement(video) : null;
        const fpsLimit = Math.max(0, Math.min(240, Number(maxFps) || 0));
        if (!window.MediaRecorder?.isTypeSupported('video/mp4') ||
            !HTMLCanvasElement.prototype.captureStream) return '当前设备不支持视频录制。';

        const canvas = document.createElement('canvas');
        const [w, h] = frameSize(video, quarterTurns);
        const sourceWidth = video.videoWidth;
        const sourceHeight = video.videoHeight;
        // Keep the source's displayed orientation and aspect ratio so landscape
        // recordings stay landscape in Photos. Bound the frame by the pixel
        // dimensions of a 4K encoder (2160 on the short side, 3840 on the long).
        const longSide = Math.max(w, h);
        const shortSide = Math.min(w, h);
        const scale = Math.min(1, 3840 / longSide, 2160 / shortSide);
        const even = value => Math.max(2, 2 * Math.round(value / 2));
        canvas.width = even(w * scale);
        canvas.height = even(h * scale);
        const context = canvas.getContext('2d', {alpha: false});
        let stream;
        let recorder;
        let disconnectAudio;
        let mseAudio = null;
        let cancelled = false;
        current = {id, preparing: true, stop() { cancelled = true; }};
        function releaseTracks() {
            disconnectAudio?.();
            stream?.getTracks().forEach(track => track.stop());
        }
        try {
            paintFrame(context, video, quarterTurns);
            stream = canvas.captureStream(fpsLimit > 0 ? fpsLimit : 120);
            if (includeAudio) {
                if (!(audio && tryDirectAudio(audio, stream))) {
                    mseAudio = await prepareMSEAudio(video, id);
                    if (!mseAudio) {
                        if (!audio) throw new Error('请先打开直播声音，或选择「静音」。');
                        disconnectAudio = await addBridgeAudio(audio, stream, id);
                    }
                }
            }
            if (cancelled) {
                mseAudio?.cancel();
                throw new Error('已取消录制。');
            }
            if (!video.isConnected || video.paused ||
                sourceWidth !== video.videoWidth || sourceHeight !== video.videoHeight) {
                throw new Error('播放器画面已变化，请等播放稳定后重试。');
            }
            const options = {
                mimeType: 'video/mp4',
                videoBitsPerSecond: Math.min(60000000, Math.max(2000000, canvas.width * canvas.height * 8))
            };
            if (stream.getAudioTracks().length) options.audioBitsPerSecond = 160000;
            recorder = new MediaRecorder(stream, options);
        } catch (error) {
            current = null;
            mseAudio?.cancel();
            releaseTracks();
            if (error.name === 'SecurityError') return '播放器禁止读取此媒体。';
            if (error.message) return error.message;
            if (includeAudio && stream && !stream.getAudioTracks().length) return '无法获取直播原声，可关闭「录制原声」后重试。';
            return '无法开始录制，请等画质稳定后重试。';
        }

        let pending = Promise.resolve();
        let queuedBytes = 0;
        let failed = false;
        let frameID;
        let videoFrameID;
        let fallbackTimer;
        let drawGeneration = 0;
        let frameMode = 'raf';
        let lastDraw = -1;
        let lastAccepted = 0;
        let videoFrameCallbacks = 0;
        let interruptedAt = null;
        let stopping = false;
        function cleanup() {
            clearInterval(watch);
            clearTimeout(fallbackTimer);
            drawGeneration++;
            if (frameID !== undefined) cancelAnimationFrame(frameID);
            if (videoFrameID !== undefined && typeof video.cancelVideoFrameCallback === 'function') {
                try { video.cancelVideoFrameCallback(videoFrameID); } catch {}
            }
            releaseTracks();
        }
        function stop() {
            if (stopping) return;
            stopping = true;
            if (recorder.state !== 'inactive') recorder.stop();
        }
        function renderCurrentFrame(now, generation) {
            if (stopping || generation !== drawGeneration) return;
            if (video.readyState < 2 || video.currentTime === lastDraw) return;
            const interval = fpsLimit > 0 ? (1000 / fpsLimit) * 0.9 : 0;
            if (interval && now - lastAccepted < interval) return;
            try {
                paintFrame(context, video, quarterTurns);
                lastDraw = video.currentTime;
                lastAccepted = now;
            } catch (error) {
                if (error.name !== 'InvalidStateError') stop();
            }
        }
        function scheduleFrames(generation) {
            if (stopping || generation !== drawGeneration) return;
            if (frameMode === 'video') {
                videoFrameID = video.requestVideoFrameCallback(() => {
                    if (stopping || generation !== drawGeneration) return;
                    videoFrameCallbacks++;
                    renderCurrentFrame(performance.now(), generation);
                    scheduleFrames(generation);
                });
            } else {
                frameID = requestAnimationFrame(function loop(now) {
                    if (stopping || generation !== drawGeneration) return;
                    renderCurrentFrame(now, generation);
                    frameID = requestAnimationFrame(loop);
                });
            }
        }
        function startFrames() {
            drawGeneration++;
            const generation = drawGeneration;
            if (typeof video.requestVideoFrameCallback === 'function') {
                frameMode = 'video';
                scheduleFrames(generation);
                fallbackTimer = setTimeout(() => {
                    if (stopping || generation !== drawGeneration || frameMode !== 'video') return;
                    if (videoFrameCallbacks === 0) {
                        drawGeneration++;
                        if (videoFrameID !== undefined && typeof video.cancelVideoFrameCallback === 'function') {
                            try { video.cancelVideoFrameCallback(videoFrameID); } catch {}
                        }
                        frameMode = 'raf';
                        scheduleFrames(drawGeneration);
                    }
                }, 400);
            } else {
                frameMode = 'raf';
                scheduleFrames(generation);
            }
        }
        const watch = setInterval(() => {
            if (video.ended || video.error) return stop();
            const interrupted = !video.isConnected || video.paused || stream.getVideoTracks()[0].muted;
            if (!interrupted) interruptedAt = null;
            else if (interruptedAt === null) interruptedAt = performance.now();
            else if (performance.now() - interruptedAt >= 10000) stop();
        }, 500);

        recorder.ondataavailable = event => {
            const blob = event.data;
            if (failed || !blob.size) return;
            queuedBytes += blob.size;
            if (queuedBytes > 32 * 1024 * 1024) {
                failed = true;
                stop();
                return;
            }
            // Wait for each write before sending the next piece, including the final MP4 fragment.
            pending = pending.then(async () => {
                if (failed) return;
                const size = 192 * 1024;
                for (let i = 0; i < blob.size; i += size) {
                    const data = await readChunk(blob.slice(i, i + size));
                    await bridge.postMessage({id, event: 'chunk', data});
                }
                queuedBytes -= blob.size;
            }).catch(() => {
                failed = true;
                stop();
            });
        };
        recorder.onerror = () => {
            failed = true;
            stop();
        };
        recorder.onstop = async () => {
            cleanup();
            await mseAudio?.stop();
            await pending;
            current = null;
            await bridge.postMessage({id, event: failed ? 'failed' : 'finished'}).catch(() => {});
        };
        try {
            paintFrame(context, video, quarterTurns);
            const startTime = video.currentTime;
            lastDraw = startTime;
            lastAccepted = performance.now();
            mseAudio?.start(startTime);
            startFrames();
            recorder.start(1000);
            current = {id, stop, video};
            return '';
        } catch {
            current = null;
            mseAudio?.cancel();
            cleanup();
            return '当前播放器不支持此录制方式。';
        }
    }

    window.roomRecorder = {
        start,
        setExpanded,
        rotate,
        resumeAfterBackground,
        enterPictureInPicture,
        audioReady() {
            const video = playingVideo();
            return !!(video && audioElement(video));
        },
        dimensions() {
            const video = playingVideo();
            return video ? [video.videoWidth, video.videoHeight] : null;
        },
        stop(id) {
            if (current?.id !== id) return false;
            const started = !current.preparing;
            current.stop();
            return started;
        }
    };
})();
