// This script runs in the app's isolated WKContentWorld, in the main frame only.
(() => {
    if (location.protocol !== 'https:' || !/(^|\.)stripchat\.com$/.test(location.hostname)) return;
    const bridge = window.webkit.messageHandlers.videoRecording;
    let current = null;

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

    function start(id) {
        if (current) return '录制正在进行中。';
        const video = [...document.querySelectorAll('video')]
            .filter(v => !v.paused && !v.ended && v.readyState >= 2 && v.videoWidth && visibleArea(v))
            .sort((a, b) => visibleArea(b) - visibleArea(a))[0];
        if (!video) return '请先在直播间内播放视频，再开始录制。';
        if (!window.MediaRecorder?.isTypeSupported('video/mp4') ||
            !HTMLCanvasElement.prototype.captureStream) return '当前设备不支持视频录制。';

        const canvas = document.createElement('canvas');
        canvas.width = video.videoWidth;
        canvas.height = video.videoHeight;
        const context = canvas.getContext('2d', {alpha: false});
        let stream;
        let recorder;
        try {
            context.drawImage(video, 0, 0);
            stream = canvas.captureStream(30);
            recorder = new MediaRecorder(stream, {mimeType: 'video/mp4'});
        } catch (error) {
            stream?.getTracks().forEach(track => track.stop());
            return error.name === 'SecurityError' ? '播放器禁止读取此视频画面。' : '无法初始化视频录制。';
        }

        let pending = Promise.resolve();
        let queuedBytes = 0;
        let failed = false;
        let frameID;
        let stopping = false;
        function cleanup() {
            clearInterval(watch);
            if (frameID !== undefined) video.cancelVideoFrameCallback(frameID);
            stream.getTracks().forEach(track => track.stop());
        }
        function stop() {
            if (stopping) return;
            stopping = true;
            if (recorder.state !== 'inactive') recorder.stop();
        }
        function draw() {
            if (stopping) return;
            try {
                context.drawImage(video, 0, 0, canvas.width, canvas.height);
                frameID = video.requestVideoFrameCallback(draw);
            } catch {
                failed = true;
                stop();
            }
        }
        const watch = setInterval(() => {
            if (!video.isConnected || video.ended || video.paused || video.error ||
                stream.getVideoTracks()[0].muted) stop();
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
            current = {id, stop};
            return '';
        } catch {
            cleanup();
            return '当前播放器不支持此录制方式。';
        }
    }

    window.roomRecorder = {
        start,
        stop(id) {
            if (current?.id !== id) return false;
            current.stop();
            return true;
        }
    };
})();
