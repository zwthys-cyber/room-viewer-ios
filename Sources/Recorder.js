// This script runs in the app's isolated WKContentWorld, in the main frame only.
(() => {
    if (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(location.hostname)) return;
    const bridge = window.webkit.messageHandlers.videoRecording;
    let current = null;
    let expandedVideo = null;
    let restoreLayout = null;
    let audioContext;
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
        if (expandedVideo?.isConnected && !expandedVideo.paused) return expandedVideo;
        return [...document.querySelectorAll('video')]
            .filter(v => !v.paused && !v.ended && v.readyState >= 2 && v.videoWidth && visibleArea(v))
            .sort((a, b) => visibleArea(b) - visibleArea(a))[0];
    }

    // Preserve the original inline player and its audio/video tracks during layout changes.
    function setExpanded(expand) {
        if (!expand) {
            restoreLayout?.();
            return true;
        }
        const video = current?.video || playingVideo();
        if (!video?.isConnected) return false;
        if (expandedVideo === video) return true;
        restoreLayout?.();
        const changes = [];
        function override(node, styles) {
            for (const [key, value] of Object.entries(styles)) {
                const previous = node.style.getPropertyValue(key);
                const priority = node.style.getPropertyPriority(key);
                changes.push(() => node.style.setProperty(key, previous, priority));
                node.style.setProperty(key, value, 'important');
            }
        }
        for (let parent = video.parentElement; parent; parent = parent.parentElement) {
            override(parent, {transform: 'none', filter: 'none', perspective: 'none',
                contain: 'none', 'will-change': 'auto', 'clip-path': 'none',
                overflow: 'visible', 'z-index': '2147483646'});
        }
        override(video, {position: 'fixed', inset: '0', margin: '0', width: '100%',
            height: '100%', 'max-width': 'none', 'max-height': 'none', transform: 'none',
            'object-fit': 'contain', 'z-index': '2147483647', background: 'black', 'pointer-events': 'none'});
        expandedVideo = video;
        restoreLayout = () => {
            changes.reverse().forEach(restore => restore());
            expandedVideo = null;
            restoreLayout = null;
        };
        return true;
    }

    async function addPlayerAudio(video, stream) {
        const input = video.srcObject?.getAudioTracks?.().find(t => t.readyState === 'live' && t.enabled);
        if (input) {
            // Only the clone belongs to this recording. The player retains the original.
            stream.addTrack(input.clone());
            return;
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

    async function start(id, includeAudio, target) {
        if (current) return '录制正在进行中。';
        const video = playingVideo();
        if (!video) return '请先在直播间内播放视频，再开始录制。';
        if (Math.min(video.videoWidth, video.videoHeight) < target) return '请等待播放器切换到目标分辨率。';
        if (includeAudio && (video.muted || video.volume === 0)) return '请先打开直播声音，或关闭「录制原声」。';
        if (!window.MediaRecorder?.isTypeSupported('video/mp4') ||
            !HTMLCanvasElement.prototype.captureStream) return '当前设备不支持视频录制。';

        const canvas = document.createElement('canvas');
        canvas.width = video.videoWidth;
        canvas.height = video.videoHeight;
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
            context.drawImage(video, 0, 0);
            stream = canvas.captureStream(60);
            if (includeAudio) disconnectAudio = await addPlayerAudio(video, stream);
            if (cancelled || !video.isConnected || video.paused ||
                canvas.width !== video.videoWidth || canvas.height !== video.videoHeight) {
                throw new Error('Playback changed');
            }
            const options = {
                mimeType: 'video/mp4',
                videoBitsPerSecond: Math.min(40000000, Math.max(2000000, canvas.width * canvas.height * 8))
            };
            if (includeAudio) options.audioBitsPerSecond = 160000;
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
        let interruptedAt = null;
        let stopping = false;
        function cleanup() {
            clearInterval(watch);
            if (frameID !== undefined) video.cancelVideoFrameCallback(frameID);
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
                if (video.readyState >= 2) context.drawImage(video, 0, 0, canvas.width, canvas.height);
                frameID = video.requestVideoFrameCallback(draw);
            } catch (error) {
                if (error.name === 'InvalidStateError') frameID = video.requestVideoFrameCallback(draw);
                else stop();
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
            await pending;
            current = null;
            await bridge.postMessage({id, event: failed ? 'failed' : 'finished'}).catch(() => {});
        };
        try {
            frameID = video.requestVideoFrameCallback(draw);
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
        audioReady() {
            const video = playingVideo();
            return !!video && !video.muted && video.volume > 0;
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
