// This script runs in the app's isolated WKContentWorld, in the main frame only.
(() => {
    if (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(location.hostname)) return;
    const bridge = window.webkit.messageHandlers.videoRecording;
    let current = null;
    let audioContext;
    let expanded = null;
    let quarterTurns = 0;
    const audioSources = new WeakMap();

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
            if (!video.isConnected || performance.now() - state.lastUpdate > 5000) {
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

    function audioElement(video) {
        if (!video || video.muted || video.volume === 0 ||
            video.srcObject?.getAudioTracks?.().length === 0 || video.audioTracks?.length === 0) {
            // Some players render the room's audio and video in separate elements.
            const audible = [...document.querySelectorAll('audio')].filter(a =>
                !a.paused && !a.ended && !a.muted && a.volume > 0 && a.readyState >= 2);
            if (audible.length === 1) return audible[0];
        }
        return video;
    }

    async function addPlayerAudio(video, stream) {
        const input = video.srcObject?.getAudioTracks?.().find(t => t.readyState === 'live' && t.enabled);
        if (input) {
            // Only the clone belongs to this recording. The player retains the original.
            stream.addTrack(input.clone());
            return;
        }
        if (typeof video.captureStream === 'function') {
            const captured = video.captureStream();
            const track = captured.getAudioTracks().find(t => t.readyState === 'live' && t.enabled);
            captured.getTracks().filter(t => t !== track).forEach(t => t.stop());
            if (track) {
                stream.addTrack(track);
                return;
            }
        }
        if (video.srcObject?.getAudioTracks || video.audioTracks?.length === 0) {
            throw new Error('No audio track');
        }

        audioContext ??= new AudioContext();
        if (audioContext.state !== 'running') {
            await Promise.race([audioContext.resume(), new Promise(resolve => setTimeout(resolve, 2000))]);
            if (audioContext.state !== 'running') throw new Error('Audio unavailable');
        }
        // Web Audio allows one media element source per player. Keep its speaker
        // connection for playback and use a separate, short-lived recording branch.
        let source = audioSources.get(video);
        if (!source) {
            source = audioContext.createMediaElementSource(video);
            source.connect(audioContext.destination);
            audioSources.set(video, source);
        }
        const output = audioContext.createMediaStreamDestination();
        stream.addTrack(output.stream.getAudioTracks()[0]);
        source.connect(output);
        return () => source.disconnect(output);
    }

    async function start(id, includeAudio, target, backupAvailable = false) {
        if (current) return '录制正在进行中。';
        const video = playingVideo();
        if (!video) return '请先在直播间内播放视频，再开始录制。';
        if (Math.min(video.videoWidth, video.videoHeight) < target) return '请等待播放器切换到目标分辨率。';
        const audio = includeAudio ? audioElement(video) : null;
        if (includeAudio && !backupAvailable && (audio.muted || audio.volume === 0)) return '请先打开直播声音，或关闭「录制原声」。';
        if (!window.MediaRecorder?.isTypeSupported('video/mp4') ||
            !HTMLCanvasElement.prototype.captureStream) return '当前设备不支持视频录制。';

        const canvas = document.createElement('canvas');
        const [w, h] = frameSize(video, quarterTurns);
        const sourceWidth = video.videoWidth;
        const sourceHeight = video.videoHeight;
        // Keep portrait sources native. Fit landscape frames in a portrait canvas
        // without cropping, bounded by the pixel dimensions of a 4K portrait encoder.
        const width = Math.min(w, 2160);
        const height = w > h ? width * 16 / 9 : h * width / w;
        canvas.width = 2 * Math.ceil(width / 2);
        canvas.height = 2 * Math.ceil(Math.min(height, 3840) / 2);
        const context = canvas.getContext('2d', {alpha: false});
        let stream;
        let recorder;
        let disconnectAudio;
        let cancelled = false;
        current = {id, preparing: true, stop() { cancelled = true; }};
        function releaseTracks() {
            disconnectAudio?.();
            stream?.getTracks().forEach(track => track.stop());
        }
        try {
            paintFrame(context, video, quarterTurns);
            stream = canvas.captureStream(60);
            if (audio && !audio.muted && audio.volume > 0) {
                try {
                    disconnectAudio = await addPlayerAudio(audio, stream);
                } catch (error) {
                    if (!backupAvailable) throw error;
                }
            }
            if (cancelled || !video.isConnected || video.paused ||
                sourceWidth !== video.videoWidth || sourceHeight !== video.videoHeight) {
                throw new Error('Playback changed');
            }
            const options = {
                mimeType: 'video/mp4',
                videoBitsPerSecond: Math.min(40000000, Math.max(2000000, canvas.width * canvas.height * 8))
            };
            if (stream.getAudioTracks().length) options.audioBitsPerSecond = 160000;
            recorder = new MediaRecorder(stream, options);
        } catch (error) {
            current = null;
            releaseTracks();
            if (error.name === 'SecurityError') return '播放器禁止读取此媒体。';
            if (includeAudio && stream && !stream.getAudioTracks().length) return '无法获取直播原声，可关闭「录制原声」后重试。';
            return '无法开始录制，请等画质稳定后重试。';
        }

        let pending = Promise.resolve();
        let queuedBytes = 0;
        let failed = false;
        let frameID;
        let lastDraw = -1;
        let interruptedAt = null;
        let stopping = false;
        function cleanup() {
            clearInterval(watch);
            if (frameID !== undefined) cancelAnimationFrame(frameID);
            releaseTracks();
        }
        function stop() {
            if (stopping) return;
            stopping = true;
            if (recorder.state !== 'inactive') recorder.stop();
        }
        function draw() {
            if (stopping) return;
            try {
                if (video.readyState >= 2 && video.currentTime !== lastDraw) {
                    paintFrame(context, video, quarterTurns);
                    lastDraw = video.currentTime;
                }
            } catch (error) {
                if (error.name !== 'InvalidStateError') return stop();
            }
            frameID = requestAnimationFrame(draw);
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
            await pending;
            current = null;
            await bridge.postMessage({id, event: failed ? 'failed' : 'finished'}).catch(() => {});
        };
        try {
            frameID = requestAnimationFrame(draw);
            recorder.start(1000);
            current = {id, stop, video};
            return '';
        } catch {
            current = null;
            cleanup();
            return '当前播放器不支持此录制方式。';
        }
    }

    window.roomRecorder = {
        start,
        setExpanded,
        rotate,
        audioReady() {
            const video = playingVideo();
            const audio = video && audioElement(video);
            return !!audio && !audio.muted && audio.volume > 0;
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
