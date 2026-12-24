'use strict';

const PKG = typeof TARGET_PKG !== 'undefined' ? TARGET_PKG : 'call';
const MODE = typeof CAPTURE_MODE !== 'undefined' ? CAPTURE_MODE : 'egl';
const USE_FIFO = typeof STREAM_FIFO !== 'undefined' ? STREAM_FIFO : false;
const DIRECT_FEED = typeof USE_DIRECT_FEED !== 'undefined' ? USE_DIRECT_FEED : true;
const DIAG_MODE = typeof ENABLE_DIAG !== 'undefined' ? ENABLE_DIAG : false;
const OUT_DIR = `/data/user/0/${PKG}/files/sg_dump`;
const FALLBACK_DIR = `/data/data/${PKG}/cache`;

const libc = Process.findModuleByName('libc.so');
const fnMkdir = libc ? new NativeFunction(libc.findExportByName('mkdir'), 'int', ['pointer', 'int']) : null;
const fnAccess = libc ? new NativeFunction(libc.findExportByName('access'), 'int', ['pointer', 'int']) : null;
const pMkfifo = libc ? libc.findExportByName('mkfifo') : null;
const fnMkfifo = pMkfifo ? new NativeFunction(pMkfifo, 'int', ['pointer', 'int']) : null;
const fnOpen = libc ? new NativeFunction(libc.findExportByName('open'), 'int', ['pointer', 'int', 'int']) : null;
const fnWrite = libc ? new NativeFunction(libc.findExportByName('write'), 'long', ['int', 'pointer', 'ulong']) : null;
const fnClose = libc ? new NativeFunction(libc.findExportByName('close'), 'int', ['int']) : null;
const pUnlink = libc ? libc.findExportByName('unlink') : null;
const fnUnlink = pUnlink ? new NativeFunction(pUnlink, 'int', ['pointer']) : null;
const pFcntl = libc ? libc.findExportByName('fcntl') : null;
const fnFcntl = pFcntl ? new NativeFunction(pFcntl, 'int', ['int', 'int', 'int']) : null;

const O_WRONLY = 1;
const O_NONBLOCK = 0x800; // ARM64 Linux O_NONBLOCK (04000 octal)
const F_SETFL = 4;
const F_SETPIPE_SZ = 1031;

const O_CREAT = 0x40;    // ARM64 Linux O_CREAT (0100 octal)
const O_APPEND = 0x400;  // ARM64 Linux O_APPEND (02000 octal)
const _openFds = new Set();     // v1.9.37: raw fds we opened (FIFOs / dump files)
const _disposers = [];
function trackFd(fd) { if (fd >= 0) _openFds.add(fd); return fd; }
function closeFd(fd) {
    try { if (fd >= 0 && fnClose) fnClose(fd); } catch (e) {}
    _openFds.delete(fd);
}
// v1.9.37: on unload, close every fd we opened. Without this the target app keeps the FIFO write end
// open forever, so the ffmpeg encoder never sees EOF and lingers (plus the pipe buffers stay pinned).
rpc.exports = {
    dispose() {
        for (const f of _disposers) { try { f(); } catch (e) {} }
        for (const fd of Array.from(_openFds)) closeFd(fd);
    }
};

const pIoctl = libc ? libc.findExportByName('ioctl') : null;
const fnIoctl = pIoctl ? new NativeFunction(pIoctl, 'int', ['int', 'int', '...', 'pointer']) : null;
const pPoll = libc ? libc.findExportByName('poll') : null;
const fnPoll = pPoll ? new NativeFunction(pPoll, 'int', ['pointer', 'ulong', 'int']) : null;
const _pollBuf = Memory.alloc(8);
const _nreadBuf = Memory.alloc(4);
const FIONREAD = 0x541B;

// Bytes still unread in the pipe (0 if unknown). Non-zero means the reader is behind.
function fifoBacklog(fd) {
    try {
        if (!fnIoctl) return 0;
        _nreadBuf.writeS32(0);
        if (fnIoctl(fd, FIONREAD, _nreadBuf) !== 0) return 0;
        return _nreadBuf.readS32();
    } catch (e) { return 0; }
}

function waitWritable(fd, ms) {
    try {
        if (!fnPoll) { Thread.sleep(ms / 1000); return; }
        _pollBuf.writeS32(fd);
        _pollBuf.add(4).writeS16(4);   // POLLOUT
        _pollBuf.add(6).writeS16(0);
        fnPoll(_pollBuf, 1, ms);
    } catch (e) { Thread.sleep(0.002); }
}

// Write one whole frame to a NON-blocking pipe, waiting for the reader but never longer than
// budgetMs. Returns bytes written (< total means the budget ran out or the reader is gone).
function writeFrameBounded(fd, bufPtr, total, budgetMs) {
    let sent = 0;
    const t0 = Date.now();
    while (sent < total) {
        const n = fnWrite(fd, bufPtr.add(sent), total - sent).toNumber();
        if (n > 0) { sent += n; continue; }
        if (Date.now() - t0 > budgetMs) return sent;
        waitWritable(fd, 4);
    }
    return sent;
}

const _diagHits = {};
const _diagFpDone = {};
let _diagStarted = false;

function diagEnsureDir() {
    try {
        if (fnMkdir) fnMkdir(Memory.allocUtf8String(OUT_DIR), 0o777);
    } catch (e) {}
}

function writeDiagLine(fname, text) {
    if (!DIAG_MODE || !fnOpen || !fnWrite || !fnClose) return;
    try {
        diagEnsureDir();
        const path = `${OUT_DIR}/${fname}`;
        const fd = fnOpen(Memory.allocUtf8String(path), O_WRONLY | O_CREAT | O_APPEND, 0o666);
        if (fd < 0) return;
        const buf = Memory.allocUtf8String(text + '\n');
        let n = 0;
        while (n < 65536 && buf.add(n).readU8() !== 0) n++;
        if (n > 0) writeAll(fd, buf, n);
        fnClose(fd);
    } catch (e) {}
}

function diagCount(tag) {
    _diagHits[tag] = (_diagHits[tag] || 0) + 1;
    return _diagHits[tag];
}

function diagHex64(p, len) {
    try {
        if (!p || p.isNull() || p.compare(ptr('0x10000')) <= 0) return '';
        const n = Math.min(Math.max(len || 64, 0), 64);
        if (n <= 0) return '';
        const ab = p.readByteArray(n);
        if (!ab) return '';
        const u8 = new Uint8Array(ab);
        let s = '';
        for (let i = 0; i < u8.length; i++) {
            s += (u8[i] < 16 ? '0' : '') + u8[i].toString(16) + (i + 1 < u8.length ? ' ' : '');
        }
        return s;
    } catch (e) {
        return '';
    }
}

function diagFingerprint(tag, ctx, tid, bufPtr, bufLen) {
    const h = diagCount(tag);
    if (!DIAG_MODE) return;
    const fpKey = `${tag}_${tid}`;
    const done = _diagFpDone[fpKey] || 0;
    if (done >= 3) return;
    _diagFpDone[fpKey] = done + 1;
    try {
        const parts = [`[${Date.now()}] FP ${tag} #${h} pid=${Process.id} tid=${tid}`];
        if (ctx) {
            const regs = [];
            for (const r of ['x0', 'x1', 'x2', 'x3', 'x4', 'x5', 'x6', 'x7', 'x8', 'lr']) {
                try { if (ctx[r] !== undefined) regs.push(`${r}=${ctx[r]}`); } catch (e) {}
            }
            if (regs.length) parts.push('  regs: ' + regs.join(' '));
            try {
                const bt = Thread.backtrace(ctx, Backtracer.FUZZY).slice(0, 8).map(addr => {
                    try {
                        const sym = DebugSymbol.fromAddress(addr);
                        const mod = sym.moduleName || '?';
                        const nm = sym.name || addr.toString();
                        return `${mod}!${nm}`;
                    } catch (e) {
                        return addr.toString();
                    }
                });
                if (bt.length) parts.push('  bt: ' + bt.join(' <- '));
            } catch (e) {
                parts.push('  bt_err: ' + e);
            }
        }
        const hx = diagHex64(bufPtr, bufLen);
        if (hx) parts.push('  hex: ' + hx);
        writeDiagLine('diag_detail.log', parts.join('\n'));
    } catch (e) {}
}

function writeDiagChunked(fname, lines) {
    if (!lines || !lines.length) return;
    let buf = [];
    let len = 0;
    for (let i = 0; i < lines.length; i++) {
        const l = lines[i];
        if (buf.length > 0 && len + l.length + 1 > 32768) {
            writeDiagLine(fname, buf.join('\n'));
            buf = [];
            len = 0;
        }
        buf.push(l);
        len += l.length + 1;
    }
    if (buf.length > 0) writeDiagLine(fname, buf.join('\n'));
}

function dumpDiagSymbols() {
    if (!DIAG_MODE) return;
    try {
        const modRe = /cluster|andromeda|webrtc|jingle|orca|msys|media|opus|vpx|dav1d|stagefright|codec|omx|egl|gles|av1|h264|h265|hevc|avc|vp8|vp9|voip|whatsapp|ffmpeg|x264|x265|openh264/i;
        const expRe = /EncodedImage|VideoFrame|Decode|Encode|Keyframe|KeyFrame|PLI|FIR|Rtp|Opus|opus_|CreateEm|CreateEP|Surface|Texture|Camera|Capture|AudioTrack|VideoSink|VideoSource|queueInputBuffer|InputBuffer|MediaCodec|Codec2|voip|whatsapp/i;
        const mods = Process.enumerateModules();
        const appMods = [];
        const sysMods = [];
        for (const m of mods) {
            const isAppMod = !!(m.path && !/^\/(system|apex|vendor)\//.test(m.path));
            if (isAppMod) appMods.push(m);
            else if (modRe.test(m.name)) sysMods.push(m);
        }
        const ordered = appMods.map(m => ({ m, isAppMod: true })).concat(sysMods.map(m => ({ m, isAppMod: false })));
        const lines = [
            `=== PROBE_SYMBOLS ${new Date().toISOString()} pid=${Process.id} mode=${MODE} pkg=${PKG} TOTAL_MODS=${mods.length} APP_MODS=${appMods.length} SYS_MODS=${sysMods.length} ===`
        ];
        for (const entry of ordered) {
            const m = entry.m;
            const isAppMod = entry.isAppMod;
            lines.push(`MOD ${m.name} base=${m.base} size=${m.size}${isAppMod ? ' path=' + m.path : ''}`);
            if (isAppMod || /libcluster|libandromeda|libwebrtc|libjingle|liborca|libopus|libvpx|libdav1d|libmedia_jni|libstagefright\.so|libsfplugin_ccodec\.so|libcodec2_client|libttmplayer|libttffmpeg/i.test(m.name)) {
                try {
                    const exps = m.enumerateExports();
                    let kept = 0;
                    for (const ex of exps) {
                        if (ex.type === 'function' && expRe.test(ex.name)) {
                            lines.push(`  EXP ${ex.name} @ ${ex.address}`);
                            kept++;
                            if (kept >= 400) { lines.push('  ... (capped at 400)'); break; }
                        }
                    }
                } catch (e) {
                    lines.push(`  EXP_ERR ${e}`);
                }
            }
        }
        writeDiagChunked('probe_symbols.log', lines);
        console.log(`[+] Diag symbol dump written (${OUT_DIR}/probe_symbols.log, appMods=${appMods.length}, sysMods=${sysMods.length})`);
    } catch (e) {
        console.log(`[!] dumpDiagSymbols error: ${e}`);
    }
}

function startDiagBackground() {
    if (!DIAG_MODE || _diagStarted) return;
    _diagStarted = true;
    setTimeout(dumpDiagSymbols, 2000);
    setInterval(() => {
        try {
            writeDiagLine('diag_hook_heartbeat.log', `HOOK_HB|${Date.now()}|pid=${Process.id}|mode=${MODE}|hits=${JSON.stringify(_diagHits)}`);
        } catch (e) {}
    }, 10000);
}
startDiagBackground();

function writeAll(fd, bufPtr, totalBytes) {
    let sent = 0;
    let retries = 0;
    while (sent < totalBytes) {
        const n = fnWrite(fd, bufPtr.add(sent), totalBytes - sent).toNumber();
        if (n > 0) {
            sent += n;
            retries = 0;
        } else {
            retries++;
            if (retries > 8) return sent;
            Thread.sleep(0.002);
        }
    }
    return sent;
}

function ensureOutDir() {
    try {
        if (fnMkdir && fnAccess) {
            const pOut = Memory.allocUtf8String(OUT_DIR);
            fnMkdir(pOut, 0o777);
            if (fnAccess(pOut, 2) === 0) return OUT_DIR;
            const pFb = Memory.allocUtf8String(FALLBACK_DIR);
            if (fnAccess(pFb, 2) === 0) return FALLBACK_DIR;
        }
    } catch (e) {}
    return OUT_DIR;
}

const ACTIVE_DIR = ensureOutDir();

// Minimal RFC 3533 / RFC 7845 Ogg Opus writer (zero re-encoding for raw Opus packets)
const OGG_CRC_TABLE = (function () {
    const t = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
        let r = i << 24;
        for (let j = 0; j < 8; j++) {
            r = (r & 0x80000000) ? (((r << 1) ^ 0x04c11db7) >>> 0) : ((r << 1) >>> 0);
        }
        t[i] = r >>> 0;
    }
    return t;
})();

function oggCrc32(bytes) {
    let crc = 0;
    for (let i = 0; i < bytes.length; i++) {
        crc = (((crc << 8) >>> 0) ^ OGG_CRC_TABLE[((crc >>> 24) ^ bytes[i]) & 0xff]) >>> 0;
    }
    return crc >>> 0;
}

function opusPacketSamples48k(u8) {
    if (!u8 || u8.length < 1) return 960;
    const toc = u8[0];
    const config = (toc >> 3) & 0x1f;
    let frameSamples = 960;
    if (config < 12) {
        frameSamples = [480, 960, 1920, 2880][config % 4];
    } else if (config < 16) {
        frameSamples = (config % 2 === 0) ? 480 : 960;
    } else {
        frameSamples = [120, 240, 480, 960][config % 4];
    }
    const code = toc & 0x03;
    let frames = 1;
    if (code === 1 || code === 2) frames = 2;
    else if (code === 3 && u8.length >= 2) frames = u8[1] & 0x3f;
    if (frames < 1) frames = 1;
    return frameSamples * frames;
}

function createOggOpusWriter(path, channels) {
    const file = new File(path, 'wb');
    const serial = (Math.floor(Math.random() * 0x7fffffff) ^ Process.id) >>> 0;
    let seq = 0;
    let granule = 0;
    let closed = false;

    function writePage(payload, headerType, granPos) {
        if (closed) return;
        const segs = [];
        let rem = payload.length;
        while (rem >= 255) {
            segs.push(255);
            rem -= 255;
        }
        segs.push(rem);

        const page = new Uint8Array(27 + segs.length + payload.length);
        const dv = new DataView(page.buffer);
        // "OggS"
        page[0] = 0x4f; page[1] = 0x67; page[2] = 0x67; page[3] = 0x53;
        page[4] = 0; // version
        page[5] = headerType;
        const lo = granPos >>> 0;
        const hi = Math.floor(granPos / 0x100000000) >>> 0;
        dv.setUint32(6, lo, true);
        dv.setUint32(10, hi, true);
        dv.setUint32(14, serial, true);
        dv.setUint32(18, seq >>> 0, true);
        seq++;
        dv.setUint32(22, 0, true); // CRC placeholder
        page[26] = segs.length;
        for (let i = 0; i < segs.length; i++) page[27 + i] = segs[i];
        page.set(payload, 27 + segs.length);
        dv.setUint32(22, oggCrc32(page), true);
        file.write(page.buffer);
    }

    // OpusHead (RFC 7845)
    const head = new Uint8Array(19);
    const hdv = new DataView(head.buffer);
    const magicHead = [0x4f, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64]; // "OpusHead"
    head.set(magicHead, 0);
    head[8] = 1; // version
    head[9] = channels || 1;
    hdv.setUint16(10, 312, true); // pre-skip
    hdv.setUint32(12, 48000, true); // input sample rate
    hdv.setInt16(16, 0, true); // output gain
    head[18] = 0; // channel mapping family
    writePage(head, 0x02, 0); // BOS

    // OpusTags
    const vendor = 'StreamCapture';
    const tags = new Uint8Array(8 + 4 + vendor.length + 4);
    const tdv = new DataView(tags.buffer);
    const magicTags = [0x4f, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73]; // "OpusTags"
    tags.set(magicTags, 0);
    tdv.setUint32(8, vendor.length, true);
    for (let i = 0; i < vendor.length; i++) tags[12 + i] = vendor.charCodeAt(i);
    tdv.setUint32(12 + vendor.length, 0, true); // 0 comments
    writePage(tags, 0x00, 0);
    file.flush();

    const startWallMs = Date.now();
    const SILENCE_40MS = new Uint8Array([0x30]); // RFC 6716: 1-byte SILK MB 40ms DTX/silence
    let paddedSil = 0;

    return {
        writePacket(u8) {
            // Keep Ogg timeline synced to real call wall-clock time by padding silence/DTX gaps
            const targetGran = Math.max(0, Math.floor((Date.now() - startWallMs) * 48));
            let gap = targetGran - granule;
            let guard = 0;
            while (gap >= 4800 && guard < 250) { // >100ms drift -> insert 40ms DTX silence frames
                granule += 1920;
                writePage(SILENCE_40MS, 0x00, granule);
                gap -= 1920;
                paddedSil++;
                guard++;
            }
            granule += opusPacketSamples48k(u8);
            writePage(u8, 0x00, granule);
            if (seq % 50 === 0) file.flush();
        },
        getPaddedCount() { return paddedSil; },
        flush() {
            if (!closed) file.flush();
        },
        close() {
            if (!closed) {
                closed = true;
                try { file.flush(); file.close(); } catch (e) {}
            }
        }
    };
}

// Live PCM -> FIFO pipe helper (dynamically drained by Termux ffmpeg so no .pcm piles up on disk)
function createAudioFifoWriter(name) {
    const useFifo = USE_FIFO && fnMkfifo && fnOpen && fnWrite;
    const path = `${ACTIVE_DIR}/${name}.${useFifo ? 'fifo' : 'pcm'}`;
    let pPath = null;
    let fd = -1;
    let fallbackFile = null;
    let chunks = 0;

    if (useFifo) {
        pPath = Memory.allocUtf8String(path);
        fnMkfifo(pPath, 0o666);
        console.log(`[+] Created live audio FIFO -> ${path}`);
    } else {
        fallbackFile = new File(path, 'ab');
        console.log(`[+] Opened fallback PCM (no ffmpeg FIFO) -> ${path}`);
    }

    return {
        isFifo: useFifo,
        write(ptr, byteLen) {
            if (byteLen <= 0) return;
            if (useFifo) {
                if (fd < 0) {
                    fd = trackFd(fnOpen(pPath, O_WRONLY | O_NONBLOCK, 0));
                    if (fd < 0) return; // wait until ffmpeg opens reader end
                    if (fnFcntl) {
                        fnFcntl(fd, F_SETFL, 0);
                        fnFcntl(fd, F_SETPIPE_SZ, 1048576);
                    }
                    console.log(`[+] Audio FIFO connected to ffmpeg: ${name} (fd=${fd})`);
                }
                const written = writeAll(fd, ptr, byteLen);
                if (written === byteLen) {
                    chunks++;
                    if (chunks === 1 || chunks % 500 === 0) {
                        console.log(`[+] Live audio FIFO ${name}: ${chunks} chunks`);
                    }
                } else {
                    closeFd(fd);
                    fd = -1;
                }
            } else if (fallbackFile) {
                const ab = ptr.readByteArray(byteLen);
                if (ab) {
                    fallbackFile.write(ab);
                    chunks++;
                    if (chunks % 50 === 0) fallbackFile.flush();
                }
            }
        }
    };
}

function recordStreamStart(fname, ms) {
    try {
        const tf = new File(`${ACTIVE_DIR}/sg_timing.log`, 'a');
        tf.write(`START|${fname}|${ms}\n`);
        tf.flush();
        tf.close();
    } catch (e) {}
}

function recordStreamLast(fname, ms) {
    try {
        const tf = new File(`${ACTIVE_DIR}/sg_timing.log`, 'a');
        tf.write(`LAST|${fname}|${ms}\n`);
        tf.flush();
        tf.close();
    } catch (e) {}
}

function writeIvfHeaderBytes(fourcc, width, height) {
    const hdr = new Uint8Array(32);
    const dv = new DataView(hdr.buffer);
    hdr.set([0x44, 0x4b, 0x49, 0x46], 0);
    dv.setUint16(4, 0, true);
    dv.setUint16(6, 32, true);
    for (let i = 0; i < 4; i++) hdr[8 + i] = fourcc.charCodeAt(i);
    dv.setUint16(12, width || 1280, true);
    dv.setUint16(14, height || 720, true);
    dv.setUint32(16, 1000, true);
    dv.setUint32(20, 1, true);
    dv.setUint32(24, 0, true);
    return hdr.buffer;
}

function writeIvfFrameBytes(size, ptsUs) {
    const hdr = new Uint8Array(12);
    const dv = new DataView(hdr.buffer);
    dv.setUint32(0, size, true);
    const ts = Math.floor(ptsUs / 1000);
    dv.setUint32(4, ts >>> 0, true);
    dv.setUint32(8, Math.floor(ts / 0x100000000) >>> 0, true);
    return hdr.buffer;
}

function codecInfoFromMime(mime) {
    let ext = 'bin';
    let tag = 'raw';
    let fourcc = null;
    if (mime.includes('avc')) { ext = 'h264'; tag = 'h264'; }
    else if (mime.includes('hevc')) { ext = 'h265'; tag = 'hevc'; }
    else if (mime.includes('vp8')) { ext = 'ivf'; tag = 'vp8'; fourcc = 'VP80'; }
    else if (mime.includes('vp9')) { ext = 'ivf'; tag = 'vp9'; fourcc = 'VP90'; }
    else if (mime.includes('av01')) { ext = 'ivf'; tag = 'av1'; fourcc = 'AV01'; }
    return { ext, tag, fourcc };
}

console.log(`[*] Hook PID=${Process.id} PKG=${PKG} MODE=${MODE} FIFO=${USE_FIFO} DIRECT=${DIRECT_FEED} DIR=${ACTIVE_DIR} Frida=${Frida.version}`);

// MODE: egl (libEGL.so!eglSwapBuffers + libGLESv2.so!glReadPixels -> live FIFO or .raw)
if (MODE === 'egl') {
    (function initEglHook() {
        const egl = Process.findModuleByName('libEGL.so');
        const gles = Process.findModuleByName('libGLESv2.so');
        if (!egl || !gles) {
            console.log(`[!] Missing libEGL.so (${!!egl}) or libGLESv2.so (${!!gles})`);
            return;
        }
        const pSwap = egl.findExportByName('eglSwapBuffers');
        const pQuery = egl.findExportByName('eglQuerySurface');
        const pRead = gles.findExportByName('glReadPixels');
        if (!pSwap || !pQuery || !pRead) {
            console.log(`[!] Missing EGL/GLES exports`);
            return;
        }

        const fnQuery = new NativeFunction(pQuery, 'uint', ['pointer', 'pointer', 'int', 'pointer']);
        const fnRead = new NativeFunction(pRead, 'void', ['int', 'int', 'int', 'int', 'uint', 'uint', 'pointer']);

        const EGL_WIDTH = 0x3057;
        const EGL_HEIGHT = 0x3056;
        const GL_RGBA = 0x1908;
        const GL_UNSIGNED_BYTE = 0x1401;
        const valPtr = Memory.alloc(4);
        const pSnapFlag = Memory.allocUtf8String(`${ACTIVE_DIR}/snap.flag`);

        const resSlots = new Map();
        let totalFrames = 0;
        let errCount = 0;

        console.log(`[+] Hooking libEGL.so!eglSwapBuffers in PID=${Process.id}`);
        Interceptor.attach(pSwap, {
            onEnter(args) {
                diagFingerprint('eglSwapBuffers', this.context, this.threadId, null, 0);
                let currentPath = '';
                try {
                    const dpy = args[0];
                    const surf = args[1];
                    const surfKey = surf.toString();

                    let w = 0;
                    let h = 0;
                    if (fnQuery(dpy, surf, EGL_WIDTH, valPtr)) w = valPtr.readS32();
                    if (fnQuery(dpy, surf, EGL_HEIGHT, valPtr)) h = valPtr.readS32();
                    if (w < 200 || h < 200) return;

                    const resKey = `${w}x${h}`;
                    let slots = resSlots.get(resKey);
                    if (!slots) {
                        slots = [];
                        resSlots.set(resKey, slots);
                    }

                    const now = Date.now();
                    let entry = slots.find(s => s.surfKey === surfKey);
                    if (!entry) {
                        entry = slots.find(s => (now - s.lastSeenMs) > 400);
                        if (entry) {
                            console.log(`[+] Rebinding ${resKey} slot #${entry.slotIdx} (${entry.surfKey} -> ${surfKey})`);
                            entry.surfKey = surfKey;
                        } else {
                            const slotIdx = slots.length;
                            const byteLen = w * h * 4;
                            const ts = Math.floor(now / 1000);
                            const useFifo = USE_FIFO && fnMkfifo && fnOpen && fnWrite;
                            currentPath = `${ACTIVE_DIR}/egl_${w}x${h}_rgba_${ts}_s${slotIdx}.${useFifo ? 'fifo' : 'raw'}`;

                            if (useFifo) {
                                const pPath = Memory.allocUtf8String(currentPath);
                                fnMkfifo(pPath, 0o666);
                                entry = {
                                    slotIdx, surfKey, w, h, byteLen,
                                    buf: Memory.alloc(byteLen),
                                    isFifo: true,
                                    pPath,
                                    fd: -1,
                                    file: null,
                                    path: currentPath,
                                    lastMs: 0,
                                    lastSeenMs: now,
                                    count: 0
                                };
                                console.log(`[+] Created live FIFO ${w}x${h} slot #${slotIdx} -> ${currentPath}`);
                            } else {
                                entry = {
                                    slotIdx, surfKey, w, h, byteLen,
                                    buf: Memory.alloc(byteLen),
                                    isFifo: false,
                                    pPath: null,
                                    fd: -1,
                                    file: new File(currentPath, 'ab'),
                                    path: currentPath,
                                    lastMs: 0,
                                    lastSeenMs: now,
                                    count: 0
                                };
                                console.log(`[+] EGL surface ${surfKey} (${w}x${h} slot #${slotIdx}) -> ${currentPath}`);
                            }
                            slots.push(entry);
                        }
                    }
                    entry.lastSeenMs = now;
                    currentPath = entry.path;

                    const minGap = (w * h >= 900000) ? 66 : 50;
                    if (now - entry.lastMs < minGap) return;
                    entry.lastMs = now;

                    if (fnAccess && fnAccess(pSnapFlag, 0) === 0) {
                        if (fnUnlink) fnUnlink(pSnapFlag);
                        fnRead(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, entry.buf);
                        const snapPath = `${ACTIVE_DIR}/snap_${w}x${h}_rgba_${Math.floor(now / 1000)}.raw`;
                        const sf = new File(snapPath, 'wb');
                        const sdata = entry.buf.readByteArray(entry.byteLen);
                        if (sdata) { sf.write(sdata); sf.flush(); }
                        sf.close();
                        console.log(`[+] Snapshot saved: ${snapPath}`);
                    }
                    if (entry.isFifo) {
                        if (entry.fd < 0) {
                            entry.fd = trackFd(fnOpen(entry.pPath, O_WRONLY | O_NONBLOCK, 0));
                            if (entry.fd < 0) return;
                            // v1.9.37: stay O_NONBLOCK. The old code cleared it, so a slow encoder
                            // blocked the app's RenderThread inside write() (UI freeze / ANR).
                            if (fnFcntl) fnFcntl(entry.fd, F_SETPIPE_SZ, 2097152);
                            console.log(`[+] Live FIFO connected to ffmpeg (fd=${entry.fd})`);
                        }
                        // Encoder still busy with the previous frame -> drop this frame BEFORE the
                        // expensive glReadPixels, instead of queueing up and stalling the render thread.
                        if (fifoBacklog(entry.fd) > 0) {
                            entry.dropped = (entry.dropped || 0) + 1;
                            if (entry.dropped === 1 || entry.dropped % 100 === 0) {
                                console.log(`[!] Encoder behind; dropped ${entry.dropped} frame(s) (${w}x${h})`);
                            }
                            return;
                        }
                        fnRead(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, entry.buf);
                        const written = writeFrameBounded(entry.fd, entry.buf, entry.byteLen, 250);
                        if (written === entry.byteLen) {
                            entry.count++;
                            totalFrames++;
                            if (entry.count === 1 || entry.count % 30 === 0) {
                                console.log(`[+] Live MKV stream ${surfKey} (${w}x${h}): ${entry.count} frames`);
                            }
                        } else {
                            console.log(`[!] Partial FIFO write (${written}/${entry.byteLen}); closing`);
                            closeFd(entry.fd);
                            entry.fd = -1;
                        }
                    } else {
                        fnRead(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, entry.buf);
                        const data = entry.buf.readByteArray(entry.byteLen);
                        if (data) {
                            entry.file.write(data);
                            entry.count++;
                            totalFrames++;
                            if (entry.count % 15 === 0) entry.file.flush();
                            if (entry.count === 1 || entry.count % 30 === 0) {
                                console.log(`[+] EGL ${surfKey} (${w}x${h}): ${entry.count} frames (total=${totalFrames})`);
                            }
                        }
                    }
                } catch (e) {
                    errCount++;
                    if (errCount <= 3) console.log(`[!] EGL hook error (${currentPath}): ${e}`);
                }
            }
        });
    })();
}

// MODE: mediacodec (NDK libmediandk.so)
if (MODE === 'mediacodec') {
    (function initNativeNdkHook() {
        let attached = false;
        const streams = new Map();
        const configuredFormats = new Map();
        let frameCount = 0;

        function tryAttach() {
            if (attached) return true;
            const mod = Process.findModuleByName('libmediandk.so');
            if (!mod) return false;

            const pQueue = mod.findExportByName('AMediaCodec_queueInputBuffer');
            const pGetBuf = mod.findExportByName('AMediaCodec_getInputBuffer');
            const pGetFmt = mod.findExportByName('AMediaCodec_getInputFormat');
            const pConfigure = mod.findExportByName('AMediaCodec_configure');
            const pFmtStr = mod.findExportByName('AMediaFormat_getString');
            const pFmtInt = mod.findExportByName('AMediaFormat_getInt32');
            const pFmtBuf = mod.findExportByName('AMediaFormat_getBuffer');
            const pFmtDel = mod.findExportByName('AMediaFormat_delete');

            if (!pQueue || !pGetBuf) return false;

            attached = true;
            console.log(`[+] Found libmediandk.so @ ${mod.base}; hooking AMediaCodec_queueInputBuffer`);

            const fnGetBuf = new NativeFunction(pGetBuf, 'pointer', ['pointer', 'size_t', 'pointer']);
            const fnGetFmt = pGetFmt ? new NativeFunction(pGetFmt, 'pointer', ['pointer']) : null;
            const fnFmtStr = pFmtStr ? new NativeFunction(pFmtStr, 'bool', ['pointer', 'pointer', 'pointer']) : null;
            const fnFmtInt = pFmtInt ? new NativeFunction(pFmtInt, 'bool', ['pointer', 'pointer', 'pointer']) : null;
            const fnFmtBuf = pFmtBuf ? new NativeFunction(pFmtBuf, 'bool', ['pointer', 'pointer', 'pointer', 'pointer']) : null;
            const fnFmtDel = pFmtDel ? new NativeFunction(pFmtDel, 'void', ['pointer']) : null;

            const kMime = Memory.allocUtf8String('mime');
            const kWidth = Memory.allocUtf8String('width');
            const kHeight = Memory.allocUtf8String('height');
            const kCsd0 = Memory.allocUtf8String('csd-0');
            const kCsd1 = Memory.allocUtf8String('csd-1');
            const outPtr = Memory.alloc(Process.pointerSize);
            const outSize = Memory.alloc(Process.pointerSize);
            const outInt = Memory.alloc(4);

            function readFmtMetadata(fmtPtr) {
                let mime = '';
                let width = 0;
                let height = 0;
                let csd0 = null;
                let csd1 = null;
                if (fnFmtStr && fnFmtStr(fmtPtr, kMime, outPtr)) {
                    const sPtr = outPtr.readPointer();
                    if (!sPtr.isNull()) mime = sPtr.readUtf8String() || '';
                }
                if (fnFmtInt && fnFmtInt(fmtPtr, kWidth, outInt)) width = outInt.readS32();
                if (fnFmtInt && fnFmtInt(fmtPtr, kHeight, outInt)) height = outInt.readS32();
                if (fnFmtBuf) {
                    if (fnFmtBuf(fmtPtr, kCsd0, outPtr, outSize)) {
                        const bPtr = outPtr.readPointer();
                        const bLen = outSize.readU32();
                        if (!bPtr.isNull() && bLen > 0) csd0 = bPtr.readByteArray(bLen);
                    }
                    if (fnFmtBuf(fmtPtr, kCsd1, outPtr, outSize)) {
                        const bPtr = outPtr.readPointer();
                        const bLen = outSize.readU32();
                        if (!bPtr.isNull() && bLen > 0) csd1 = bPtr.readByteArray(bLen);
                    }
                }
                return { mime, width, height, csd0, csd1 };
            }

            if (pConfigure) {
                Interceptor.attach(pConfigure, {
                    onEnter(args) {
                        try {
                            const key = args[0].toString();
                            if (!args[1].isNull()) configuredFormats.set(key, readFmtMetadata(args[1]));
                        } catch (e) {}
                    }
                });
            }

            function getNativeStream(codecPtr) {
                const key = codecPtr.toString();
                if (streams.has(key)) return streams.get(key);

                let meta = null;
                if (fnGetFmt) {
                    const fmtPtr = fnGetFmt(codecPtr);
                    if (!fmtPtr.isNull()) {
                        meta = readFmtMetadata(fmtPtr);
                        if (fnFmtDel) fnFmtDel(fmtPtr);
                    }
                }
                if ((!meta || !meta.mime) && configuredFormats.has(key)) {
                    meta = configuredFormats.get(key);
                }
                if (!meta || !meta.mime || !meta.mime.startsWith('video/')) {
                    streams.set(key, null);
                    return null;
                }

                const { ext, tag, fourcc } = codecInfoFromMime(meta.mime);
                const res = (meta.width && meta.height) ? `${meta.width}x${meta.height}` : 'unknown';
                const ts = Math.floor(Date.now() / 1000);
                const path = `${ACTIVE_DIR}/ndk_${tag}_${res}_${ts}_${key}.${ext}`;
                const file = new File(path, 'ab');

                if (fourcc) {
                    file.write(writeIvfHeaderBytes(fourcc, meta.width, meta.height));
                } else {
                    if (meta.csd0) file.write(meta.csd0);
                    if (meta.csd1) file.write(meta.csd1);
                }
                file.flush();

                const entry = { file, isIvf: !!fourcc, path };
                streams.set(key, entry);
                console.log(`[+] Hooked NDK ${meta.mime} (${res}) -> ${path}`);
                return entry;
            }

            Interceptor.attach(pQueue, {
                onEnter(args) {
                    try {
                        const codecPtr = args[0];
                        const idx = args[1].toInt32();
                        const offset = args[2].toInt32();
                        const size = args[3].toInt32();
                        const pts = Number(args[4].toString());
                        if (size <= 0) return;

                        const entry = getNativeStream(codecPtr);
                        if (!entry) return;

                        const bufPtr = fnGetBuf(codecPtr, idx, outSize);
                        if (bufPtr.isNull()) return;
                        const data = bufPtr.add(offset).readByteArray(size);
                        if (!data) return;

                        if (entry.isIvf) entry.file.write(writeIvfFrameBytes(size, pts));
                        entry.file.write(data);
                        frameCount++;
                        if (frameCount % 30 === 0) entry.file.flush();
                        if (frameCount === 1 || frameCount % 60 === 0) {
                            console.log(`[+] NDK PID ${Process.id}: Captured ${frameCount} frames (last=${size}B)`);
                        }
                    } catch (err) {
                        console.log(`[!] NDK hook error: ${err}`);
                    }
                }
            });
            return true;
        }

        if (!tryAttach()) {
            const timer = setInterval(() => {
                if (tryAttach()) clearInterval(timer);
            }, 1500);
        }
    })();

    // Pure-native C++ Stagefright MediaCodec capture (verified live on TikTok Asia PID=19866, no Java bridge needed in Frida 17)
    (function initNativeStagefrightCapture() {
        const hooked = new Set();
        const sfStreams = new Map();
        let sfFrames = 0;

        function detectBitstream(u8) {
            if (!u8 || u8.length < 4) return null;
            if (u8[0] === 0 && u8[1] === 0 && ((u8[2] === 0 && u8[3] === 1) || u8[2] === 1)) {
                // Scan Annex-B start codes across the probed buffer to avoid mislabeling HEVC as H.264
                let sawHevcSlice = false;
                for (let i = 0; i + 4 < u8.length; i++) {
                    if (u8[i] === 0 && u8[i + 1] === 0 && (u8[i + 2] === 1 || (u8[i + 2] === 0 && u8[i + 3] === 1))) {
                        const nOff = u8[i + 2] === 1 ? i + 3 : i + 4;
                        if (nOff < u8.length) {
                            const b0 = u8[nOff];
                            const hevcType = (b0 >> 1) & 0x3f;
                            const h264Type = b0 & 0x1f;
                            if (hevcType === 32 || hevcType === 33 || hevcType === 34) {
                                return { ext: 'h265', tag: 'hevc', fourcc: null };
                            }
                            if (h264Type === 7 || h264Type === 8) {
                                return { ext: 'h264', tag: 'h264', fourcc: null };
                            }
                            if (nOff + 1 < u8.length) {
                                const b1 = u8[nOff + 1];
                                if ((b0 & 0x80) === 0 && (b0 & 0x01) === 0 && b1 >= 1 && b1 <= 7 &&
                                    (hevcType === 19 || hevcType === 20 || hevcType === 21 || hevcType === 1 || hevcType === 0)) {
                                    sawHevcSlice = true;
                                }
                            }
                        }
                        i = nOff;
                    }
                }
                if (sawHevcSlice) return { ext: 'h265', tag: 'hevc', fourcc: null };
                return { ext: 'h264', tag: 'h264', fourcc: null };
            }
            if (u8.length >= 6 && (u8[0] & 1) === 0 && u8[3] === 0x9d && u8[4] === 0x01 && u8[5] === 0x2a) {
                return { ext: 'ivf', tag: 'vp8', fourcc: 'VP80' };
            }
            if (u8.length >= 7 && (u8[0] & 0xc0) === 0x80 &&
                ((u8[3] === 0x49 && u8[4] === 0x83 && u8[5] === 0x42) ||
                 (u8[4] === 0x49 && u8[5] === 0x83 && u8[6] === 0x42))) {
                return { ext: 'ivf', tag: 'vp9', fourcc: 'VP90' };
            }
            if (u8.length >= 3 && (u8[0] & 0x80) === 0 && (u8[0] & 0x01) === 0) {
                const t = (u8[0] >> 3) & 0x0f;
                const hasExt = (u8[0] & 0x04) !== 0;
                const hasSize = (u8[0] & 0x02) !== 0;
                if (!hasExt && hasSize && ((t === 2 && u8[1] === 0x00) || ((t === 1 || t === 6) && u8[1] > 0))) {
                    return { ext: 'ivf', tag: 'av1', fourcc: 'AV01' };
                }
            }
            return null;
        }

        const SF_OFFS = [16, 24, 32, 40, 48, 56, 64, 8, 72, 80, 88, 96, 104, 112, 120, 128];
        const SUB_OFFS = [16, 24, 32, 40, 48, 8, 56, 64];

        function hexPreview(ab) {
            if (!ab) return '';
            const u = new Uint8Array(ab);
            const parts = [];
            for (let i = 0; i < Math.min(12, u.length); i++) {
                parts.push(u[i].toString(16).padStart(2, '0'));
            }
            return parts.join(' ');
        }

        function isValidPtr(p) {
            return p && !p.isNull() && p.compare(ptr('0x10000')) > 0;
        }

        function findDataPtrInBufObj(bufObj, offset, size) {
            const probeLen = Math.min(24, size);
            // Pass 1: direct uint8_t* mData pointer inside MediaCodecBuffer
            for (const off of SF_OFFS) {
                try {
                    const p = bufObj.add(off).readPointer();
                    if (!isValidPtr(p)) continue;
                    const head = p.add(offset).readByteArray(probeLen);
                    if (!head) continue;
                    const det = detectBitstream(new Uint8Array(head));
                    if (det) return { off, subOff: -1, ptr: p, det };
                } catch (e) {}
            }
            // Pass 2: 1-level sp<ABuffer> indirection (MediaCodecBuffer -> ABuffer -> mData)
            for (const off of SF_OFFS) {
                try {
                    const sub = bufObj.add(off).readPointer();
                    if (!isValidPtr(sub)) continue;
                    for (const subOff of SUB_OFFS) {
                        try {
                            const p = sub.add(subOff).readPointer();
                            if (!isValidPtr(p)) continue;
                            const head = p.add(offset).readByteArray(probeLen);
                            if (!head) continue;
                            const det = detectBitstream(new Uint8Array(head));
                            if (det) return { off, subOff, ptr: p, det };
                        } catch (e) {}
                    }
                } catch (e) {}
            }
            return null;
        }

        function dumpBufObjCandidates(bufObj, offset, size) {
            const out = [];
            const probeLen = Math.min(12, size);
            for (const off of SF_OFFS) {
                try {
                    const p = bufObj.add(off).readPointer();
                    if (!isValidPtr(p)) continue;
                    try {
                        const h = hexPreview(p.add(offset).readByteArray(probeLen));
                        if (h) out.push(`+${off}->${p}[${h}]`);
                    } catch (e) {}
                    if (out.length >= 6) break;
                } catch (e) {}
            }
            if (out.length < 6) {
                for (const off of SF_OFFS) {
                    try {
                        const sub = bufObj.add(off).readPointer();
                        if (!isValidPtr(sub)) continue;
                        for (const subOff of SUB_OFFS) {
                            try {
                                const p = sub.add(subOff).readPointer();
                                if (!isValidPtr(p)) continue;
                                const h = hexPreview(p.add(offset).readByteArray(probeLen));
                                if (h) {
                                    out.push(`+${off}->+${subOff}[${h}]`);
                                    break;
                                }
                            } catch (e) {}
                        }
                    } catch (e) {}
                    if (out.length >= 8) break;
                }
            }
            return out.join(' | ');
        }

        function tryAttachSf() {
            const sf = Process.findModuleByName('libstagefright.so');
            if (!sf) return;
            const pQueue = sf.findExportByName('_ZN7android10MediaCodec16queueInputBufferEmmmljPNS_7AStringE');
            const pGetBuf = sf.findExportByName('_ZNK7android10MediaCodec14getInputBufferEmPNS_2spINS_16MediaCodecBufferEEE')
                || sf.findExportByName('_ZN7android10MediaCodec14getInputBufferEmPNS_2spINS_16MediaCodecBufferEEE');
            if (pQueue && !hooked.has('sf_qib')) {
                hooked.add('sf_qib');
                const fnGetBuf = pGetBuf ? new NativeFunction(pGetBuf, 'int', ['pointer', 'ulong', 'pointer']) : null;
                let pDecStrong = null;
                for (const mName of ['libutils.so', 'libstagefright.so']) {
                    const m = Process.findModuleByName(mName);
                    if (!m) continue;
                    const sym = m.findExportByName('_ZNK7android7RefBase9decStrongEPKv');
                    if (sym) { pDecStrong = sym; break; }
                }
                const fnDecStrong = pDecStrong ? new NativeFunction(pDecStrong, 'void', ['pointer', 'pointer']) : null;
                const spByTid = new Map();
                let logStErr = 0;
                let logNullBuf = 0;
                let logNoMatch = 0;
                console.log(`[+] Hooking libstagefright.so!MediaCodec::queueInputBuffer @ ${pQueue} (getInputBuffer=${!!fnGetBuf}, decStrong=${!!fnDecStrong})`);
                Interceptor.attach(pQueue, {
                    onEnter(args) {
                        try {
                            const codecPtr = args[0];
                            const idx = args[1].toUInt32();
                            const offset = args[2].toUInt32();
                            const size = args[3].toUInt32();
                            const ptsUs = args[4].toNumber ? args[4].toNumber() : parseInt(args[4].toString(), 16);
                            if (!fnGetBuf) {
                                diagCount('sf_no_getbuf');
                                return;
                            }
                            if (size <= 0 || size > 4 * 1024 * 1024) {
                                diagCount('sf_bad_size');
                                return;
                            }
                            diagCount('sf_queueInputBuffer');
                            let spOut = spByTid.get(this.threadId);
                            if (!spOut) {
                                spOut = Memory.alloc(16);
                                spByTid.set(this.threadId, spOut);
                            }
                            spOut.writePointer(ptr(0));
                            const st = fnGetBuf(codecPtr, idx, spOut);
                            if (st !== 0) {
                                diagCount('sf_st_err');
                                if (logStErr < 3) {
                                    logStErr++;
                                    console.log(`[!] SF getInputBuffer st=${st} codec=${codecPtr} idx=${idx} off=${offset} sz=${size}`);
                                }
                                return;
                            }
                            const bufObj = spOut.readPointer();
                            if (bufObj.isNull()) {
                                diagCount('sf_null_buf');
                                if (logNullBuf < 3) {
                                    logNullBuf++;
                                    console.log(`[!] SF getInputBuffer returned null bufObj (codec=${codecPtr} idx=${idx} sz=${size})`);
                                }
                                return;
                            }
                            try {
                                const key = codecPtr.toString();
                                let entry = sfStreams.get(key);
                                if (!entry) {
                                    const hit = findDataPtrInBufObj(bufObj, offset, size);
                                    if (!hit) {
                                        diagCount('sf_no_match');
                                        if (logNoMatch < 3) {
                                            logNoMatch++;
                                            const cands = dumpBufObjCandidates(bufObj, offset, size);
                                            console.log(`[!] SF no bitstream match #${logNoMatch}: codec=${codecPtr} idx=${idx} off=${offset} sz=${size} bufObj=${bufObj} cands={${cands || 'none'}}`);
                                        }
                                        return;
                                    }
                                    const startMs = Date.now();
                                    const ts = Math.floor(startMs / 1000);
                                    const fname = `ndk_sf_${hit.det.tag}_${ts}.${hit.det.ext}`;
                                    const path = `${ACTIVE_DIR}/${fname}`;
                                    const file = new File(path, 'ab');
                                    const ptsFile = (hit.det.tag === 'h264' || hit.det.tag === 'hevc') ? new File(`${path}.pts`, 'ab') : null;
                                    recordStreamStart(fname, startMs);
                                    if (hit.det.fourcc) file.write(writeIvfHeaderBytes(hit.det.fourcc, 720, 1280));
                                    entry = { file, ptsFile, fname, dataOff: hit.off, subOff: hit.subOff, isIvf: !!hit.det.fourcc, tag: hit.det.tag, startMs, count: 0 };
                                    sfStreams.set(key, entry);
                                    console.log(`[+] Opened Stagefright ${hit.det.tag} (off=+${hit.off}${hit.subOff >= 0 ? '->+' + hit.subOff : ''}) -> ${path}`);
                                }
                                const dataPtr = entry.subOff >= 0
                                    ? bufObj.add(entry.dataOff).readPointer().add(entry.subOff).readPointer()
                                    : bufObj.add(entry.dataOff).readPointer();
                                if (!isValidPtr(dataPtr)) return;
                                const ab = dataPtr.add(offset).readByteArray(size);
                                if (!ab) return;
                                const nowMs = Date.now();
                                if (entry.isIvf) entry.file.write(writeIvfFrameBytes(size, ptsUs || (nowMs - entry.startMs) * 1000));
                                entry.file.write(ab);
                                if (entry.ptsFile) entry.ptsFile.write(`${nowMs - entry.startMs},${size}\n`);
                                entry.count++;
                                sfFrames++;
                                diagCount('sf_ok');
                                if (entry.count % 30 === 0) {
                                    entry.file.flush();
                                    if (entry.ptsFile) entry.ptsFile.flush();
                                    recordStreamLast(entry.fname, nowMs);
                                }
                                if (sfFrames === 1 || sfFrames % 60 === 0) {
                                    console.log(`[+] Stagefright ${entry.tag} PID ${Process.id}: ${sfFrames} frames (last=${size}B)`);
                                }
                            } finally {
                                if (fnDecStrong && !bufObj.isNull()) {
                                    try { fnDecStrong(bufObj, spOut); } catch (e) {}
                                }
                                spOut.writePointer(ptr(0));
                            }
                        } catch (e) {
                            diagCount('sf_exc');
                            if (sfFrames < 3) console.log(`[!] Stagefright capture note: ${e}`);
                        }
                    }
                });
            }
            const pQueueBatch = sf.findExportByName('_ZN7android10MediaCodec17queueInputBuffersEmmmRKNS_2spINS_13WrapperObjectINSt3__16vectorINS_14AccessUnitInfoENS3_9allocatorIS5_EEEEEEEEPNS_7AStringE');
            if (pQueueBatch && !hooked.has('sf_qibs')) {
                hooked.add('sf_qibs');
                console.log(`[+] Probing libstagefright.so!MediaCodec::queueInputBuffers (batch) @ ${pQueueBatch}`);
                Interceptor.attach(pQueueBatch, {
                    onEnter(args) {
                        diagCount('sf_queueInputBuffers');
                    }
                });
            }
            const op = Process.findModuleByName('libopus.so');
            if (op) {
                const pDec = op.findExportByName('opus_decode');
                if (pDec && !hooked.has('libopus:opus_decode')) {
                    hooked.add('libopus:opus_decode');
                    console.log(`[+] Probing libopus.so!opus_decode @ ${pDec}`);
                    Interceptor.attach(pDec, {
                        onEnter(args) {
                            diagFingerprint('libopus_decode', this.context, this.threadId, args[1], Math.min(64, args[2].toInt32() || 0));
                        }
                    });
                }
            }
        }
        tryAttachSf();
        setTimeout(tryAttachSf, 2500);
    })();

    // Java android.media.MediaCodec fallback (catches apps like TikTok that bypass NDK libmediandk.so)
    (function initJavaMediaCodecHook() {
        if (typeof Java === 'undefined' || !Java.available) {
            return;
        }
        try {
            Java.perform(function () {
                const MediaCodec = Java.use('android.media.MediaCodec');
                const MediaFormat = Java.use('android.media.MediaFormat');
                const jMeta = new Map();
                const jStreams = new Map();
                let jFrames = 0;

                function readJByteBuffer(bb, offset, size) {
                    try {
                        const env = Java.vm.getEnv();
                        const p = env.getDirectBufferAddress(bb);
                        if (p && !p.isNull()) {
                            return p.add(offset).readByteArray(size);
                        }
                    } catch (e) {}
                    try {
                        const dup = bb.duplicate();
                        dup.position(offset);
                        const arr = Java.array('byte', new Array(size).fill(0));
                        dup.get(arr, 0, size);
                        const u8 = new Uint8Array(size);
                        for (let i = 0; i < size; i++) u8[i] = arr[i] & 0xff;
                        return u8.buffer;
                    } catch (e) {}
                    return null;
                }

                try {
                    const cfgOverload = MediaCodec.configure.overload(
                        'android.media.MediaFormat',
                        'android.view.Surface',
                        'android.media.MediaCrypto',
                        'int'
                    );
                    cfgOverload.implementation = function (fmt, surf, crypto, flags) {
                        try {
                            const key = this.hashCode();
                            let mime = '';
                            let width = 0;
                            let height = 0;
                            let csd0 = null;
                            let csd1 = null;
                            if (fmt) {
                                if (fmt.containsKey('mime')) mime = String(fmt.getString('mime') || '');
                                if (fmt.containsKey('width')) width = fmt.getInteger('width');
                                if (fmt.containsKey('height')) height = fmt.getInteger('height');
                                if (fmt.containsKey('csd-0')) {
                                    const b0 = fmt.getByteBuffer('csd-0');
                                    if (b0) csd0 = readJByteBuffer(b0, b0.position(), b0.remaining());
                                }
                                if (fmt.containsKey('csd-1')) {
                                    const b1 = fmt.getByteBuffer('csd-1');
                                    if (b1) csd1 = readJByteBuffer(b1, b1.position(), b1.remaining());
                                }
                            }
                            if (mime.startsWith('video/')) {
                                jMeta.set(key, { mime, width, height, csd0, csd1 });
                                console.log(`[+] Java MediaCodec.configure: ${mime} ${width}x${height} (key=${key})`);
                            }
                        } catch (e) {}
                        return cfgOverload.call(this, fmt, surf, crypto, flags);
                    };
                } catch (e) {
                    console.log(`[!] Java MediaCodec.configure hook note: ${e}`);
                }

                const qOverload = MediaCodec.queueInputBuffer.overload('int', 'int', 'int', 'long', 'int');
                qOverload.implementation = function (idx, offset, size, pts, flags) {
                    try {
                        if (size > 0 && size < 4 * 1024 * 1024) {
                            const key = this.hashCode();
                            const meta = jMeta.get(key);
                            if (meta && meta.mime.startsWith('video/')) {
                                diagCount('java_MediaCodec');
                                const bb = this.getInputBuffer(idx);
                                if (bb) {
                                    const ab = readJByteBuffer(bb, offset, size);
                                    if (ab) {
                                        let entry = jStreams.get(key);
                                        if (!entry) {
                                            const info = codecInfoFromMime(meta.mime);
                                            const startMs = Date.now();
                                            const ts = Math.floor(startMs / 1000);
                                            const fname = `ndk_java_${info.tag}_${ts}.${info.ext}`;
                                            const path = `${ACTIVE_DIR}/${fname}`;
                                            const f = new File(path, 'ab');
                                            const pf = (info.tag === 'h264' || info.tag === 'hevc') ? new File(`${path}.pts`, 'ab') : null;
                                            recordStreamStart(fname, startMs);
                                            if (info.fourcc) {
                                                f.write(writeIvfHeaderBytes(info.fourcc, meta.width || 720, meta.height || 1280));
                                            }
                                            if (meta.csd0 && !info.fourcc) f.write(meta.csd0);
                                            if (meta.csd1 && !info.fourcc) f.write(meta.csd1);
                                            entry = { file: f, ptsFile: pf, isIvf: !!info.fourcc, startMs, count: 0 };
                                            jStreams.set(key, entry);
                                            console.log(`[+] Opened Java MediaCodec ${meta.mime} -> ${path}`);
                                        }
                                        if (entry.isIvf) entry.file.write(writeIvfFrameBytes(size, pts));
                                        entry.file.write(ab);
                                        if (entry.ptsFile) entry.ptsFile.write(`${Date.now() - entry.startMs},${size}\n`);
                                        entry.count++;
                                        jFrames++;
                                        if (entry.count % 30 === 0) {
                                            entry.file.flush();
                                            if (entry.ptsFile) entry.ptsFile.flush();
                                        }
                                        if (jFrames === 1 || jFrames % 60 === 0) {
                                            console.log(`[+] Java MediaCodec PID ${Process.id}: ${jFrames} frames (last=${size}B)`);
                                        }
                                    }
                                }
                            }
                        }
                    } catch (e) {
                        if (jFrames < 3) console.log(`[!] Java MediaCodec qInput note: ${e}`);
                    }
                    return qOverload.call(this, idx, offset, size, pts, flags);
                };
                console.log(`[+] Hooked Java android.media.MediaCodec in PID=${Process.id}`);
            });
        } catch (e) {
            console.log(`[!] initJavaMediaCodecHook error: ${e}`);
        }
    })();

    // v1.9.46: WhatsApp incoming AV1 (dav1d_send_data -> rtc_in_av1_*.ivf) + header probes (wzav1 / opus_mlow)
    (function initWhatsAppAv1Capture() {
        let attached = false;
        let ivfFile = null;
        let ivfName = '';
        let ivfStartMs = 0;
        let ivfFrames = 0;
        let ivfSawKey = false;
        let dav1dHdrLogs = 0;
        let dav1dKeyLogged = false;
        let dav1dBigLogged = false;
        let wzLogs = 0;
        let opusDecLogs = 0;
        let opusEncLogs = 0;
        let waPartnerOpus = null;
        let waPartnerOpusPkts = 0;
        let waPrimaryDecPtr = null;
        let waMicOpus = null;
        let waMicOpusPkts = 0;
        let waPrimaryEncPtr = null;
        const probeAttached = new Set();
        _disposers.push(() => {
            try {
                if (ivfFile) {
                    safeIvfTiming('LAST', ivfName, Date.now());
                    ivfFile.flush();
                    ivfFile.close();
                    ivfFile = null;
                }
            } catch (e) {}
            try { if (waPartnerOpus) { safeIvfTiming('LAST', 'audio_l_partner.ogg', Date.now()); waPartnerOpus.close(); waPartnerOpus = null; } } catch (e) {}
            try { if (waMicOpus) { safeIvfTiming('LAST', 'audio_r_mic.ogg', Date.now()); waMicOpus.close(); waMicOpus = null; } } catch (e) {}
        });

        function hexPreview(p, len) {
            try {
                if (!p || p.isNull() || p.compare(ptr('0x10000')) <= 0) return '';
                const n = Math.min(Math.max(len || 16, 0), 32);
                const ab = p.readByteArray(n);
                if (!ab) return '';
                const u = new Uint8Array(ab);
                let s = '';
                for (let i = 0; i < u.length; i++) s += (i ? ' ' : '') + u[i].toString(16).padStart(2, '0');
                return s;
            } catch (e) { return ''; }
        }

        function safeIvfTiming(tag, name, ms) {
            try {
                if (!fnOpen || !fnWrite || !fnClose) return;
                const p = `${OUT_DIR}/sg_timing.log`;
                const fd = fnOpen(Memory.allocUtf8String(p), O_WRONLY | O_CREAT | O_APPEND, 0o666);
                if (fd < 0) return;
                const line = `${tag}|${name}|${ms}\n`;
                const buf = Memory.allocUtf8String(line);
                writeAll(fd, buf, line.length);
                fnClose(fd);
            } catch (e) {}
        }

        function checkAv1Key(u8) {
            let i = 0, guard = 0;
            while (i < u8.length && guard++ < 8) {
                const b0 = u8[i];
                if ((b0 & 0x80) !== 0) return false;
                const obuType = (b0 >> 3) & 0x0f;
                if (obuType === 1) return true; // OBU_SEQUENCE_HEADER
                const hasExt = (b0 >> 2) & 1;
                const hasSize = (b0 >> 1) & 1;
                i += 1 + hasExt;
                if (!hasSize) return false;
                let sz = 0, sh = 0;
                while (i < u8.length) {
                    const byte = u8[i++];
                    sz |= (byte & 0x7f) << sh;
                    if ((byte & 0x80) === 0) break;
                    sh += 7;
                    if (sh > 28) return false;
                }
                i += sz;
            }
            return false;
        }

        function openIvfIfNeeded() {
            if (ivfFile) return true;
            try {
                try { File.mkdir(OUT_DIR); } catch (e) {}
                const ts = Math.floor(Date.now() / 1000);
                ivfName = `rtc_in_av1_${ts}.ivf`;
                ivfStartMs = Date.now();
                ivfFile = new File(`${OUT_DIR}/${ivfName}`, 'wb');
                ivfFile.write(writeIvfHeaderBytes('AV01', 1280, 720));
                ivfFile.flush();
                safeIvfTiming('START', ivfName, ivfStartMs);
                console.log(`[+] WA dav1d opened ${ivfName}`);
                return true;
            } catch (e) {
                console.log(`[!] WA dav1d openIvf error: ${e}`);
                ivfFile = null;
                return false;
            }
        }

        function tryAttach() {
            if (!Process.findModuleByName('libwhatsapp.so')) return;

            if (!attached) {
                const dav = Process.findModuleByName('libdav1d.so');
                if (dav) {
                    const pSend = dav.findExportByName('dav1d_send_data');
                    if (pSend) {
                        attached = true;
                        console.log(`[+] Hooking libdav1d.so!dav1d_send_data @ ${pSend} for WA AV1 IVF capture`);
                        Interceptor.attach(pSend, {
                            onEnter(args) {
                                this.pkt = null;
                                this.sz = 0;
                                try {
                                    const inPtr = args[1];
                                    if (!inPtr || inPtr.isNull()) return;
                                    const dataPtr = inPtr.readPointer();
                                    const sz = inPtr.add(8).readU64().toNumber();
                                    if (!dataPtr || dataPtr.isNull() || sz <= 0 || sz > 4 * 1024 * 1024) return;
                                    const ab = dataPtr.readByteArray(sz);
                                    if (ab) {
                                        this.pkt = ab;
                                        this.sz = sz;
                                    }
                                } catch (e) {}
                            },
                            onLeave(retval) {
                                if (!this.pkt || this.sz <= 0) return;
                                if (retval.toInt32() !== 0) return;
                                try {
                                    if (DIAG_MODE) diagCount('wa_dav1d_ok');
                                    const u8 = new Uint8Array(this.pkt);
                                    const isKey = checkAv1Key(u8);
                                    if (dav1dHdrLogs < 3 || (isKey && !dav1dKeyLogged) || (this.sz > 3000 && !dav1dBigLogged)) {
                                        if (dav1dHdrLogs < 3) dav1dHdrLogs++;
                                        if (isKey) dav1dKeyLogged = true;
                                        if (this.sz > 3000) dav1dBigLogged = true;
                                        let h = '';
                                        for (let i = 0; i < Math.min(24, u8.length); i++) h += (i ? ' ' : '') + u8[i].toString(16).padStart(2, '0');
                                        console.log(`[+] WA dav1d frame sz=${this.sz} seq=${isKey} hdr=${h}`);
                                    }
                                    if (!ivfSawKey) {
                                        if (!isKey) return;
                                        ivfSawKey = true;
                                    }
                                    if (!openIvfIfNeeded()) return;
                                    const ptsUs = (Date.now() - ivfStartMs) * 1000;
                                    ivfFile.write(writeIvfFrameBytes(this.sz, ptsUs));
                                    ivfFile.write(this.pkt);
                                    ivfFrames++;
                                    if (ivfFrames % 10 === 0) ivfFile.flush();
                                    if (ivfFrames === 1 || ivfFrames % 30 === 0) {
                                        safeIvfTiming('LAST', ivfName, Date.now());
                                        console.log(`[+] WA AV1 ${ivfName}: ${ivfFrames} frames`);
                                    }
                                } catch (e) {
                                    console.log(`[!] WA dav1d write error: ${e}`);
                                }
                            }
                        });
                    }
                }
            }

            // Dual-track Opus/MLow audio capture (always active for WhatsApp calls)
            const op = Process.findModuleByName('libopus_mlow.so');
            if (op && !probeAttached.has('opus_dec')) {
                const pDec = op.findExportByName('opus_decode');
                if (pDec) {
                    probeAttached.add('opus_dec');
                    console.log(`[+] Hooking libopus_mlow.so!opus_decode (WA partner audio -> Left .ogg)`);
                    Interceptor.attach(pDec, {
                        onEnter(args) {
                            try {
                                if (DIAG_MODE) diagCount('wa_opus_dec');
                                const decKey = args[0].toString();
                                const dataPtr = args[1];
                                const len = args[2].toInt32();
                                if (!dataPtr || dataPtr.isNull() || len <= 0 || len > 4000) return;
                                if (DIAG_MODE && opusDecLogs < 3) {
                                    opusDecLogs++;
                                    console.log(`[+] WA opus_dec #${opusDecLogs} len=${len} frame_size=${args[4].toInt32()} fec=${args[5].toInt32()} hdr=${hexPreview(dataPtr, 16)}`);
                                }
                                if (!waPrimaryDecPtr) {
                                    waPrimaryDecPtr = decKey;
                                } else if (waPrimaryDecPtr !== decKey) {
                                    return;
                                }
                                const ab = dataPtr.readByteArray(len);
                                if (!ab) return;
                                if (!waPartnerOpus) {
                                    try { File.mkdir(OUT_DIR); } catch (e) {}
                                    const p = `${OUT_DIR}/audio_l_partner.ogg`;
                                    waPartnerOpus = createOggOpusWriter(p, 1);
                                    safeIvfTiming('START', 'audio_l_partner.ogg', Date.now());
                                    console.log(`[+] Opened WA partner Opus (L) -> ${p}`);
                                }
                                waPartnerOpus.writePacket(new Uint8Array(ab));
                                waPartnerOpusPkts++;
                                if (waPartnerOpusPkts === 1 || waPartnerOpusPkts % 250 === 0) {
                                    safeIvfTiming('LAST', 'audio_l_partner.ogg', Date.now());
                                    console.log(`[+] WA partner Opus pkts: ${waPartnerOpusPkts} (last=${len}B)`);
                                }
                            } catch (e) {
                                if (waPartnerOpusPkts <= 3) console.log(`[!] WA opus_decode err: ${e}`);
                            }
                        }
                    });
                }
            }
            if (op && !probeAttached.has('opus_enc')) {
                const pEnc = op.findExportByName('opus_encode');
                if (pEnc) {
                    probeAttached.add('opus_enc');
                    console.log(`[+] Hooking libopus_mlow.so!opus_encode (WA mic audio -> Right .ogg)`);
                    Interceptor.attach(pEnc, {
                        onEnter(args) {
                            if (DIAG_MODE) diagCount('wa_opus_enc');
                            this.encKey = args[0].toString();
                            this.fs = args[2].toInt32();
                            this.outPtr = args[3];
                            this.maxB = args[4].toInt32();
                        },
                        onLeave(retval) {
                            try {
                                const n = retval.toInt32();
                                if (!this.outPtr || this.outPtr.isNull() || n <= 0 || n > this.maxB || n > 4000) return;
                                if (DIAG_MODE && n > 2 && opusEncLogs < 3) {
                                    opusEncLogs++;
                                    console.log(`[+] WA opus_enc #${opusEncLogs} frame_size=${this.fs} maxB=${this.maxB} outLen=${n} hdr=${hexPreview(this.outPtr, 16)}`);
                                }
                                if (!waPrimaryEncPtr) {
                                    waPrimaryEncPtr = this.encKey;
                                } else if (waPrimaryEncPtr !== this.encKey) {
                                    return;
                                }
                                const ab = this.outPtr.readByteArray(n);
                                if (!ab) return;
                                if (!waMicOpus) {
                                    try { File.mkdir(OUT_DIR); } catch (e) {}
                                    const p = `${OUT_DIR}/audio_r_mic.ogg`;
                                    waMicOpus = createOggOpusWriter(p, 1);
                                    safeIvfTiming('START', 'audio_r_mic.ogg', Date.now());
                                    console.log(`[+] Opened WA mic Opus (R) -> ${p}`);
                                }
                                waMicOpus.writePacket(new Uint8Array(ab));
                                waMicOpusPkts++;
                                if (waMicOpusPkts === 1 || waMicOpusPkts % 250 === 0) {
                                    safeIvfTiming('LAST', 'audio_r_mic.ogg', Date.now());
                                    console.log(`[+] WA mic Opus pkts: ${waMicOpusPkts} (last=${n}B)`);
                                }
                            } catch (e) {
                                if (waMicOpusPkts <= 3) console.log(`[!] WA opus_encode err: ${e}`);
                            }
                        }
                    });
                }
            }

            // Outgoing video (wzav1) output pointer probe (DIAG_MODE only)
            if (DIAG_MODE) {
                const wz = Process.findModuleByName('libwzav1.so');
                if (wz && !probeAttached.has('wz_enc')) {
                    const pWz = wz.findExportByName('wz_encoder_encode_frame');
                    if (pWz) {
                        probeAttached.add('wz_enc');
                        Interceptor.attach(pWz, {
                            onEnter(args) {
                                diagCount('wz_enc_frame');
                                this.log = false;
                                if (wzLogs < 3) {
                                    wzLogs++;
                                    this.log = true;
                                    this.idx = wzLogs;
                                    this.a1 = args[1];
                                    this.a2 = args[2];
                                }
                            },
                            onLeave(retval) {
                                if (this.log) {
                                    let a1p = '';
                                    let a1d = '';
                                    try {
                                        if (this.a1 && !this.a1.isNull()) {
                                            const p0 = this.a1.readPointer();
                                            a1p = String(p0);
                                            if (p0 && !p0.isNull() && p0.compare(ptr('0x10000')) > 0) {
                                                a1d = hexPreview(p0, 32);
                                            }
                                        }
                                    } catch (e) {}
                                    console.log(`[+] WA wz_enc #${this.idx} OUT ret=${retval} a1=${a1p} a1deref=${a1d} a2hex=${hexPreview(this.a2, 16)}`);
                                }
                            }
                        });
                    }
                }
            }
        }

        tryAttach();
        const iv = setInterval(() => {
            if (attached && probeAttached.has('opus_dec') && probeAttached.has('opus_enc') && (!DIAG_MODE || probeAttached.has('wz_enc'))) {
                clearInterval(iv);
                return;
            }
            tryAttach();
        }, 3000);
    })();
}

// MODE: anw (ANativeWindow_lock / unlockAndPost raw RGBA frame dumper)
if (MODE === 'anw') {
    (function initAnwHook() {
        const andr = Process.findModuleByName('libandroid.so');
        if (!andr) {
            console.log(`[!] libandroid.so not loaded in PID=${Process.id}`);
            return;
        }
        const pLock = andr.findExportByName('ANativeWindow_lock');
        const pUnlock = andr.findExportByName('ANativeWindow_unlockAndPost');
        if (!pLock || !pUnlock) return;

        console.log(`[+] Hooking ANativeWindow_lock & unlockAndPost in PID=${Process.id}`);
        const pendingLocks = new Map();
        const files = new Map();
        let frameCount = 0;

        Interceptor.attach(pLock, {
            onEnter(args) {
                this.win = args[0].toString();
                this.bufPtr = args[1];
            },
            onLeave(retval) {
                if (retval.toInt32() === 0 && !this.bufPtr.isNull()) {
                    pendingLocks.set(this.win, this.bufPtr);
                }
            }
        });

        Interceptor.attach(pUnlock, {
            onEnter(args) {
                try {
                    const win = args[0].toString();
                    const bufPtr = pendingLocks.get(win);
                    if (!bufPtr) return;
                    pendingLocks.delete(win);

                    const w = bufPtr.readS32();
                    const h = bufPtr.add(4).readS32();
                    const stride = bufPtr.add(8).readS32();
                    const fmt = bufPtr.add(12).readS32();
                    const bits = bufPtr.add(16).readPointer();
                    if (bits.isNull() || w <= 0 || h <= 0) return;

                    const bpp = (fmt === 4) ? 2 : 4;
                    const fmtTag = (fmt === 4) ? 'rgb565' : 'rgba';
                    const key = `${win}_${w}x${h}_${fmtTag}`;
                    let entry = files.get(key);
                    if (!entry) {
                        const ts = Math.floor(Date.now() / 1000);
                        const path = `${ACTIVE_DIR}/anw_${w}x${h}_${fmtTag}_${ts}.raw`;
                        const fd = trackFd(fnOpen(Memory.allocUtf8String(path), O_WRONLY | O_CREAT | O_APPEND, 0o666));
                        entry = { fd, path, lastMs: 0 };
                        files.set(key, entry);
                        console.log(`[+] ANativeWindow stream ${w}x${h} -> ${path}`);
                    }
                    if (entry.fd < 0) return;
                    // v1.9.37: cap at ~15 fps (was every frame = up to GB/s of raw RGBA)
                    const nowMs = Date.now();
                    if (nowMs - entry.lastMs < 66) return;
                    entry.lastMs = nowMs;

                    const rowBytes = w * bpp;
                    const strideBytes = stride * bpp;
                    if (stride === w) {
                        writeAll(entry.fd, bits, rowBytes * h);
                    } else {
                        for (let y = 0; y < h; y++) writeAll(entry.fd, bits.add(y * strideBytes), rowBytes);
                    }

                    frameCount++;
                    if (frameCount === 1 || frameCount % 30 === 0) {
                        console.log(`[+] ANativeWindow PID ${Process.id}: ${frameCount} frames (${w}x${h})`);
                    }
                } catch (e) {
                    console.log(`[!] ANativeWindow error: ${e}`);
                }
            }
        });
    })();
}

// MODE: probe (Scans ALL loaded modules for WebRTC/VPX/AV1 decoder exports + EGL/ANW hits)
if (MODE === 'probe') {
    (function initProbe() {
        const mods = Process.enumerateModules();
        console.log(`[*] Scanning ${mods.length} loaded modules for WebRTC/VPX/AV1 decoder exports...`);
        for (const m of mods) {
            try {
                const exps = m.enumerateExports().filter(e =>
                    /vpx_codec_decode|dav1d|EncodedImage|VideoDecoder|CreateBuiltinVideoDecoderFactory|WelsCreateDecoder|opus|AudioDecoder|AudioEncoder|AAudioStream|AudioTrack|AudioRecord|KeyFrame|PictureLossIndication|RequestKeyFrame|amf.*V[dh]|vns_video|vns_stream.*video|ampMedia.*Vdio|depacker/i.test(e.name)
                );
                if (exps.length > 0) {
                    console.log(`[+] ${m.name} @ ${m.base} (${exps.length} matching exports):`);
                    for (const ex of exps) {
                        console.log(`    * ${ex.name}`);
                    }
                }
            } catch (e) {}
        }

        function countHook(modName, symName) {
            const mod = Process.findModuleByName(modName);
            if (!mod) return;
            const addr = mod.findExportByName(symName);
            if (!addr) return;
            let hits = 0;
            Interceptor.attach(addr, {
                onEnter() {
                    hits++;
                    if (hits <= 3 || hits % 100 === 0) {
                        console.log(`[+] HIT ${modName}!${symName} #${hits}`);
                    }
                }
            });
            console.log(`[*] Watching ${modName}!${symName}`);
        }

        countHook('libcluster.so', '_ZN6webrtc18EncodedImageBuffer6CreateEPKhm');
        countHook('libcluster.so', '_ZN14webrtc_staging18EncodedImageBuffer6CreateEPKhm');
        countHook('libcluster.so', '_ZN6webrtc18EncodedImageBuffer6CreateEm');
        countHook('libcluster.so', '_ZN14webrtc_staging18EncodedImageBuffer6CreateEm');
        countHook('libandroid.so', 'ANativeWindow_lock');
        countHook('libEGL.so', 'eglSwapBuffers');
        countHook('libGLESv2.so', 'glTexImage2D');
        countHook('libandromeda.so', 'vns_video_depacker_helper_vp8_keyframe_check');
        countHook('libandromeda.so', 'amfRtpVHandlerSendKeyframeRequest');
        countHook('libandromeda.so', 'ampMediaSendVdioKeyFrame');
        countHook('libandromeda.so', 'vns_stream_p2c_video_request_keyframe_async');
        countHook('libandromeda.so', 'opus_decode');
        countHook('libandromeda.so', 'opus_encode');
    })();
}

// MODE: webrtc_pkt (Hooks libcluster.so EncodedImageBuffer + raw Opus both sides + optional live PCM FIFO)
if (MODE === 'webrtc_pkt') {
    (function initWebRtcPktHook() {
        const mod = Process.findModuleByName('libcluster.so');
        if (!mod) {
            console.log(`[*] PID=${Process.id}: libcluster.so not loaded; skipping`);
            return;
        }

        const outTargets = [
            '_ZN6webrtc18EncodedImageBuffer6CreateEPKhm',
            '_ZN14webrtc_staging18EncodedImageBuffer6CreateEPKhm'
        ];

        const inDiagTargets = [
            '_ZN6webrtc18EncodedImageBuffer6CreateEm',
            '_ZN14webrtc_staging18EncodedImageBuffer6CreateEm'
        ];

        function toHex(u8, maxLen) {
            const n = Math.min(u8.length, maxLen);
            let s = '';
            for (let i = 0; i < n; i++) {
                s += (i ? ' ' : '') + u8[i].toString(16).padStart(2, '0');
            }
            return s;
        }

        function hasAv1SeqHeader(u8) {
            let i = 0;
            let guard = 0;
            while (i < u8.length && guard++ < 8) {
                const b0 = u8[i];
                if ((b0 & 0x80) !== 0) return false; // forbidden bit
                const obuType = (b0 >> 3) & 0x0f;
                if (obuType === 1) return true; // OBU_SEQUENCE_HEADER
                const hasExt = (b0 >> 2) & 1;
                const hasSize = (b0 >> 1) & 1;
                i += 1 + hasExt;
                if (!hasSize) return false;
                let obuSize = 0;
                let shift = 0;
                while (i < u8.length) {
                    const byte = u8[i++];
                    obuSize |= (byte & 0x7f) << shift;
                    if ((byte & 0x80) === 0) break;
                    shift += 7;
                    if (shift > 28) return false;
                }
                i += obuSize;
            }
            return false;
        }

        function isStrictAv1Tu(u8) {
            let i = 0;
            const n = u8.length;
            if (n === 0) return false;
            let obuCount = 0;
            while (i < n) {
                const b0 = u8[i++];
                if ((b0 & 0x80) !== 0 || (b0 & 0x01) !== 0) return false;
                const t = (b0 >> 3) & 0x0f;
                if (t === 0 || (t > 8 && t !== 15)) return false;
                const hasExt = (b0 >> 2) & 1;
                const hasSize = (b0 >> 1) & 1;
                if (hasExt) {
                    if (i >= n) return false;
                    i += 1;
                }
                if (!hasSize) return false;
                let osz = 0;
                let sh = 0;
                while (true) {
                    if (i >= n) return false;
                    const b = u8[i++];
                    osz |= (b & 0x7f) << sh;
                    if ((b & 0x80) === 0) break;
                    sh += 7;
                    if (sh > 28) return false;
                }
                if (osz < 0 || i + osz > n) return false;
                i += osz;
                obuCount++;
            }
            return obuCount > 0 && i === n;
        }

        function detectCodec(u8) {
            if (u8.length >= 4 && u8[0] === 0 && u8[1] === 0 &&
                ((u8[2] === 0 && u8[3] === 1) || u8[2] === 1)) {
                return { ext: 'h264', tag: 'h264', fourcc: null };
            }
            if (u8.length >= 6 && (u8[0] & 1) === 0 &&
                u8[3] === 0x9d && u8[4] === 0x01 && u8[5] === 0x2a) {
                return { ext: 'ivf', tag: 'vp8', fourcc: 'VP80' };
            }
            if (u8.length >= 7 && (u8[0] & 0xc0) === 0x80) {
                if ((u8[3] === 0x49 && u8[4] === 0x83 && u8[5] === 0x42) ||
                    (u8[4] === 0x49 && u8[5] === 0x83 && u8[6] === 0x42)) {
                    return { ext: 'ivf', tag: 'vp9', fourcc: 'VP90' };
                }
            }
            if (u8.length >= 3 && (u8[0] & 0x80) === 0 && (u8[0] & 0x01) === 0) {
                const obuType = (u8[0] >> 3) & 0x0f;
                const hasExt = (u8[0] & 0x04) !== 0;
                const hasSize = (u8[0] & 0x02) !== 0;
                // Strict AV1 OBU validation: reject C++ metadata structs like 14 00 00 00 80 00 00 00
                if (!hasExt && obuType === 2 && hasSize && u8[1] === 0x00) {
                    return { ext: 'ivf', tag: 'av1', fourcc: 'AV01' };
                }
                if (!hasExt && hasSize && (obuType === 1 || obuType === 6) && u8[1] > 0) {
                    return { ext: 'ivf', tag: 'av1', fourcc: 'AV01' };
                }
            }
            return null;
        }

        for (const sym of outTargets) {
            const addr = mod.findExportByName(sym);
            if (!addr) continue;

            const shortTag = sym.includes('staging') ? 'rtc_stg_out' : 'rtc_out';
            let pktCount = 0;
            let file = null;
            let ptsFile = null;
            let codec = null;
            let pending = [];
            let startMs = 0;
            let seqLogged = false;

            console.log(`[+] Hooking libcluster.so!${sym} (outgoing) in PID=${Process.id}`);
            Interceptor.attach(addr, {
                onEnter(args) {
                    try {
                        const ptr = args[0];
                        const size = args[1].toInt32();
                        if (ptr.isNull() || size <= 0 || size > 4 * 1024 * 1024) return;

                        const ab = ptr.readByteArray(size);
                        if (!ab) return;
                        const u8 = new Uint8Array(ab);
                        const nowMs = Date.now();
                        if (!startMs) startMs = nowMs;

                        diagFingerprint('CreateEPKhm', this.context, this.threadId, ptr, size);
                        pktCount++;
                        if (pktCount <= 12 || pktCount % 100 === 0) {
                            console.log(`[+] ${shortTag} pkt #${pktCount}: ${size}B | ${toHex(u8, 16)}`);
                        }
                        if (!seqLogged) {
                            if (hasAv1SeqHeader(u8)) {
                                seqLogged = true;
                                console.log(`[+] ${shortTag}: AV1 HDR: OK (Sequence Header at pkt #${pktCount})`);
                            } else if (pktCount === 15 || pktCount === 100 || pktCount === 300) {
                                console.log(`[!] ${shortTag}: AV1 HDR: WAIT (no Sequence Header yet @ pkt #${pktCount})`);
                            }
                        }

                        if (!file) {
                            const detected = detectCodec(u8);
                            pending.push({ ab, size, ptsUs: (nowMs - startMs) * 1000 });
                            if (detected || pending.length >= 60) {
                                codec = detected || { ext: 'bin', tag: 'unknown', fourcc: null };
                                const ts = Math.floor(startMs / 1000);
                                const fname = `${shortTag}_${codec.tag}_${ts}.${codec.ext}`;
                                const path = `${ACTIVE_DIR}/${fname}`;
                                file = new File(path, 'ab');
                                if (codec.tag === 'h264') ptsFile = new File(`${path}.pts`, 'ab');
                                recordStreamStart(fname, startMs);
                                if (codec.fourcc) {
                                    file.write(writeIvfHeaderBytes(codec.fourcc, 1280, 720));
                                }
                                for (const p of pending) {
                                    if (codec.fourcc) file.write(writeIvfFrameBytes(p.size, p.ptsUs));
                                    file.write(p.ab);
                                    if (ptsFile) ptsFile.write(`${Math.round(p.ptsUs / 1000)},${p.size}\n`);
                                }
                                file.flush();
                                if (ptsFile) ptsFile.flush();
                                pending = [];
                                console.log(`[+] Opened ${codec.tag} bitstream -> ${path}`);
                            }
                            return;
                        }

                        if (codec.tag === 'av1' && !isStrictAv1Tu(u8)) {
                            console.log(`[diag] ${shortTag} skipped corrupt AV1 TU (${size}B): ${toHex(u8, 8)}`);
                            return;
                        }
                        if (codec.fourcc) {
                            file.write(writeIvfFrameBytes(size, (nowMs - startMs) * 1000));
                        }
                        file.write(ab);
                        if (ptsFile) ptsFile.write(`${nowMs - startMs},${size}\n`);
                        if (pktCount % 30 === 0) {
                            file.flush();
                            if (ptsFile) ptsFile.flush();
                        }
                    } catch (e) {
                        if (pktCount <= 5) console.log(`[!] ${shortTag} hook error: ${e}`);
                    }
                }
            });
        }

        // Per-thread demuxed CreateEm capture (isolates incoming partner vs outgoing encoder threads)
        for (const sym of inDiagTargets) {
            const addr = mod.findExportByName(sym);
            if (!addr) continue;
            const basePrefix = sym.includes('staging') ? 'rtc_stg' : 'rtc';
            const states = {};
            const usedDirTags = {};

            function classifyCallerDir(ctx) {
                try {
                    const bt = Thread.backtrace(ctx, Backtracer.FUZZY).slice(0, 6);
                    let sawOrca = false;
                    let sawMerged = false;
                    for (const a of bt) {
                        const s = DebugSymbol.fromAddress(a);
                        const mn = (s && s.moduleName) ? s.moduleName : '';
                        if (mn.includes('liborca')) sawOrca = true;
                        if (mn.includes('librtcmerged')) sawMerged = true;
                    }
                    let sawClusterRx = false;
                    for (const a of bt) {
                        const s = DebugSymbol.fromAddress(a);
                        const nm = (s && s.name) ? s.name : '';
                        if (nm.includes('0x289a40') || nm.includes('0x2847e4') || nm.includes('0x28638c') || nm.includes('0x2c73f0')) {
                            sawClusterRx = true;
                        }
                    }
                    if (sawOrca && !sawMerged) return 'in';
                    if (sawMerged && !sawOrca) return 'out';
                    if (sawClusterRx) return 'in';
                    return 'in';
                } catch (e) {}
                return 'in';
            }

            function getState(tid, ctx) {
                let st = states[tid];
                if (!st) {
                    const dir = classifyCallerDir(ctx);
                    let dirTag = `${basePrefix}_${dir}`;
                    if (usedDirTags[dirTag]) dirTag = `${basePrefix}_${dir}_t${tid}`;
                    usedDirTags[dirTag] = true;
                    st = {
                        tid,
                        dir,
                        dirTag,
                        hits: 0,
                        file: null,
                        ptsFile: null,
                        codec: null,
                        startMs: 0,
                        seqLogged: false,
                        loggedFail: false,
                        prevObj: null,
                        prevCands: [],
                        prevSize: 0,
                        lockedOff: null,
                        diagCount: 0,
                    };
                    states[tid] = st;
                    console.log(`[+] CreateEm thread tid=${tid} -> ${dirTag} (dir=${dir})`);
                }
                return st;
            }

            function collectCandidates(obj, size) {
                const cands = [];
                // Verified ARM64 webrtc::EncodedImageBuffer layout:
                // +0: vtable, +8: size_, +16: capacity_, +24: uint8_t* data_
                try {
                    const fSize = obj.add(8).readU64().toNumber();
                    const fCap = obj.add(16).readU64().toNumber();
                    const fData = obj.add(24).readPointer();
                    if (fSize === size && fCap >= fSize && !fData.isNull() && fData.compare(ptr('0x10000')) > 0) {
                        const test = fData.readByteArray(Math.min(16, size));
                        if (test) {
                            cands.push({ off: 24, ptr: fData, verified: true });
                            return cands;
                        }
                    }
                } catch (e) {}
                for (const off of [24, 32, 16, 40, 48, 56, 64, 8, 0]) {
                    try {
                        const p = obj.add(off).readPointer();
                        if (!p.isNull() && p.compare(ptr('0x10000')) > 0) {
                            const test = p.readByteArray(Math.min(16, size));
                            if (test) cands.push({ off, ptr: p });
                        }
                    } catch (e) {}
                }
                return cands;
            }

            function flushPrevForThread(st) {
                try {
                    if (!st.prevCands.length || st.prevSize <= 0 || st.prevSize > 2 * 1024 * 1024) return;
                    // Verify EncodedImageBuffer struct has not been freed/reused by Scudo before reading data_
                    if (st.prevObj && !st.prevObj.isNull()) {
                        try {
                            const liveSize = st.prevObj.add(8).readU64().toNumber();
                            const liveCap = st.prevObj.add(16).readU64().toNumber();
                            if (liveSize !== st.prevSize || liveCap < liveSize) {
                                st.skippedUaf = (st.skippedUaf || 0) + 1;
                                if (st.skippedUaf <= 3 || st.skippedUaf % 100 === 0) {
                                    console.log(`[diag] ${st.dirTag} skipped freed/reused buffer #${st.skippedUaf} (expect=${st.prevSize} live=${liveSize}/${liveCap})`);
                                }
                                return;
                            }
                        } catch (e) {}
                    }
                    let chosen = null;
                    let chosenAb = null;
                    let chosenU8 = null;
                    let chosenCodec = null;

                    if (st.lockedOff !== null) {
                        const hit = st.prevCands.find(c => c.off === st.lockedOff);
                        if (hit) {
                            const ab = hit.ptr.readByteArray(st.prevSize);
                            if (ab) {
                                chosen = hit;
                                chosenAb = ab;
                                chosenU8 = new Uint8Array(ab);
                                chosenCodec = st.codec || detectCodec(chosenU8);
                            }
                        }
                    } else {
                        for (const c of st.prevCands) {
                            try {
                                const headAb = c.ptr.readByteArray(Math.min(32, st.prevSize));
                                if (!headAb) continue;
                                const headU8 = new Uint8Array(headAb);
                                if (st.diagCount < 3) {
                                    console.log(`[diag] ${st.dirTag} off=+${c.off} size=${st.prevSize}B: ${toHex(headU8, 16)}`);
                                }
                                const det = detectCodec(headU8);
                                if (det) {
                                    const fullAb = c.ptr.readByteArray(st.prevSize);
                                    if (!fullAb) continue;
                                    chosen = c;
                                    chosenAb = fullAb;
                                    chosenU8 = new Uint8Array(fullAb);
                                    chosenCodec = det;
                                    st.lockedOff = c.off;
                                    console.log(`[+] ${st.dirTag} locked data pointer at +${c.off} (${det.tag})`);
                                    break;
                                }
                            } catch (e) {}
                        }
                        if (!chosen) st.diagCount++;
                    }

                    if (!chosen || !chosenAb || !chosenCodec) return;
                    if (!st.file) {
                        st.codec = chosenCodec;
                        st.startMs = Date.now();
                        const fname = `${st.dirTag}_${st.codec.tag}_${Math.floor(st.startMs / 1000)}.${st.codec.ext}`;
                        const path = `${ACTIVE_DIR}/${fname}`;
                        st.file = new File(path, 'ab');
                        if (st.codec.tag === 'h264') st.ptsFile = new File(`${path}.pts`, 'ab');
                        recordStreamStart(fname, st.startMs);
                        if (st.codec.fourcc) st.file.write(writeIvfHeaderBytes(st.codec.fourcc, 1280, 720));
                        console.log(`[+] Opened ${st.dir === 'out' ? 'outgoing' : 'partner'} ${st.codec.tag} bitstream -> ${path}`);
                    }
                    if (!st.seqLogged && hasAv1SeqHeader(chosenU8)) {
                        st.seqLogged = true;
                        console.log(`[+] ${st.dirTag}: AV1 HDR: OK`);
                    }
                    if (st.codec.tag === 'h264') {
                        const isAnnexB = chosenU8.length >= 4 && chosenU8[0] === 0 && chosenU8[1] === 0 &&
                            ((chosenU8[2] === 0 && chosenU8[3] === 1) || chosenU8[2] === 1);
                        if (!isAnnexB) {
                            st.skippedNonNal = (st.skippedNonNal || 0) + 1;
                            if (st.skippedNonNal <= 3 || st.skippedNonNal % 100 === 0) {
                                console.log(`[diag] ${st.dirTag} skipped non-H264 pkt #${st.skippedNonNal} (${st.prevSize}B): ${toHex(chosenU8, 8)}`);
                            }
                            return;
                        }
                        const nalOff = chosenU8[2] === 1 ? 3 : 4;
                        if (chosenU8.length > nalOff) {
                            const nalType = chosenU8[nalOff] & 0x1f;
                            if (nalType === 7 && !st.sawSps) { st.sawSps = true; console.log(`[+] ${st.dirTag}: H264 SPS seen`); }
                            if (nalType === 8 && !st.sawPps) { st.sawPps = true; console.log(`[+] ${st.dirTag}: H264 PPS seen`); }
                            if (nalType === 5 && !st.sawIdr) { st.sawIdr = true; console.log(`[+] ${st.dirTag}: H264 IDR seen`); }
                        }
                    }
                    if (st.codec.tag === 'av1' && !isStrictAv1Tu(chosenU8)) {
                        st.skippedBadAv1 = (st.skippedBadAv1 || 0) + 1;
                        if (st.skippedBadAv1 <= 3 || st.skippedBadAv1 % 100 === 0) {
                            console.log(`[diag] ${st.dirTag} skipped bad AV1 OBU pkt #${st.skippedBadAv1} (${st.prevSize}B): ${toHex(chosenU8, 8)}`);
                        }
                        return;
                    }
                    const pktRelMs = Date.now() - st.startMs;
                    if (st.codec.fourcc) st.file.write(writeIvfFrameBytes(st.prevSize, pktRelMs * 1000));
                    st.file.write(chosenAb);
                    if (st.ptsFile) st.ptsFile.write(`${pktRelMs},${st.prevSize}\n`);
                    if (st.hits <= 3 || st.hits % 30 === 0) {
                        st.file.flush();
                        if (st.ptsFile) st.ptsFile.flush();
                    }
                } catch (e) {
                    if (!st.loggedFail) {
                        st.loggedFail = true;
                        console.log(`[!] ${st.dirTag} read note: ${e}`);
                    }
                }
            }

            Interceptor.attach(addr, {
                onEnter(args) {
                    this.arg0 = args[0];
                    this.arg1 = args[1];
                    this.x8 = (this.context && this.context.x8) ? this.context.x8 : ptr(0);
                    this.reqSize = args[0].toInt32();
                    const st = getState(this.threadId, this.context);
                    this.sgState = st;
                    diagFingerprint('CreateEm', this.context, this.threadId, null, 0);
                    st.hits++;
                    if (st.hits <= 3 || st.hits % 250 === 0) {
                        console.log(`[+] HIT ${st.dirTag} #${st.hits} (size=${this.reqSize}B tid=${this.threadId} a1=${this.arg1} x8=${this.x8})`);
                    }
                },
                onLeave(retval) {
                    try {
                        const st = this.sgState;
                        if (!st) return;
                        flushPrevForThread(st);
                        let outObj = retval;
                        if (outObj.isNull() && !this.x8.isNull()) {
                            try {
                                const deref = this.x8.readPointer();
                                if (!deref.isNull() && deref.compare(ptr('0x10000')) > 0) {
                                    outObj = deref;
                                }
                            } catch (e) {}
                        }
                        if (st.hits <= 3) {
                            let rawHex = '<unreadable>';
                            try {
                                const r = outObj.readByteArray(64);
                                if (r) rawHex = toHex(new Uint8Array(r), 64);
                            } catch (e) { rawHex = '<err:' + e + '>'; }
                            console.log(`[diag] ${st.dirTag} #${st.hits} retval=${retval} x8=${this.x8} outObj=${outObj} size=${this.reqSize} raw64=${rawHex}`);
                        }
                        st.prevObj = (!outObj.isNull()) ? outObj : null;
                        st.prevCands = (!outObj.isNull() && this.reqSize > 0 && this.reqSize < 2 * 1024 * 1024)
                            ? collectCandidates(outObj, this.reqSize)
                            : [];
                        st.prevSize = this.reqSize;
                    } catch (e) {
                        if (this.sgState && this.sgState.hits <= 3) {
                            console.log(`[diag] ${this.sgState.dirTag} #${this.sgState.hits} onLeave err: ${e}`);
                        }
                    }
                }
            });
        }

        // Log any keyframe / PLI exports on libcluster.so (non-intrusive diagnostic)
        try {
            const kfExps = mod.enumerateExports().filter(e =>
                /RequestKeyFrame|PictureLossIndication|GenerateKeyFrame|SendKeyFrame|KeyFrame/i.test(e.name)
            );
            if (kfExps.length > 0) {
                console.log(`[+] libcluster.so keyframe syms: ${kfExps.slice(0, 6).map(x => x.name).join(', ')}`);
            }
        } catch (e) {}

        // Auto request sync frame from any active Android MediaCodec encoder (if NDK symbols loaded)
        try {
            const ndk = Process.findModuleByName('libmediandk.so');
            if (ndk) {
                const pSetP = ndk.findExportByName('AMediaCodec_setParameters');
                const pFmtNew = ndk.findExportByName('AMediaFormat_new');
                const pFmtSetI = ndk.findExportByName('AMediaFormat_setInt32');
                const pFmtDel = ndk.findExportByName('AMediaFormat_delete');
                const pQueue = ndk.findExportByName('AMediaCodec_queueInputBuffer');
                if (pSetP && pFmtNew && pFmtSetI && pFmtDel && pQueue) {
                    const fnSetP = new NativeFunction(pSetP, 'int', ['pointer', 'pointer']);
                    const fnFmtNew = new NativeFunction(pFmtNew, 'pointer', []);
                    const fnFmtSetI = new NativeFunction(pFmtSetI, 'void', ['pointer', 'pointer', 'int']);
                    const fnFmtDel = new NativeFunction(pFmtDel, 'void', ['pointer']);
                    const kReqSync = Memory.allocUtf8String('request-sync');
                    const seenCodecs = new Set();
                    Interceptor.attach(pQueue, {
                        onEnter(args) {
                            const ck = args[0].toString();
                            if (!seenCodecs.has(ck) && seenCodecs.size < 4) {
                                seenCodecs.add(ck);
                                try {
                                    const fmt = fnFmtNew();
                                    if (!fmt.isNull()) {
                                        fnFmtSetI(fmt, kReqSync, 0);
                                        fnSetP(args[0], fmt);
                                        fnFmtDel(fmt);
                                        console.log(`[+] Auto-requested sync frame on MediaCodec ${ck}`);
                                    }
                                } catch (e) {}
                            }
                        }
                    });
                }
            }
        } catch (e) {}

        // Raw Opus packet capture on liborca.so (zero re-encoding, tiny files)
        const orca = (Process.findModuleByName('liborca.so') || Process.findModuleByName('libandromeda.so'));
        const pOpusDec = orca ? orca.findExportByName('opus_decode') : null;
        const pOpusEnc = orca ? orca.findExportByName('opus_encode') : null;

        let partnerOpusWriter = null;
        let partnerOpusPkts = 0;
        let primaryDecPtr = null;
        let micOpusWriter = null;
        let micOpusPkts = 0;
        let primaryEncPtr = null;
        _disposers.push(() => {
            if (partnerOpusWriter) partnerOpusWriter.close();
            if (micOpusWriter) micOpusWriter.close();
        });

        if (pOpusDec) {
            console.log(`[+] Hooking liborca.so!opus_decode (partner raw Opus -> Left .ogg) in PID=${Process.id}`);
            Interceptor.attach(pOpusDec, {
                onEnter(args) {
                    try {
                        const decKey = args[0].toString();
                        const dataPtr = args[1];
                        const len = args[2].toInt32();
                        diagFingerprint('opus_decode', this.context, this.threadId, dataPtr, len);
                        if (dataPtr.isNull() || len <= 0 || len > 4000) return;
                        if (!primaryDecPtr) {
                            primaryDecPtr = decKey;
                            console.log(`[+] Locked primary OpusDecoder ${decKey}`);
                        } else if (primaryDecPtr !== decKey) {
                            return;
                        }
                        const ab = dataPtr.readByteArray(len);
                        if (!ab) return;
                        if (!partnerOpusWriter) {
                            const p = `${ACTIVE_DIR}/audio_l_partner.ogg`;
                            partnerOpusWriter = createOggOpusWriter(p, 1);
                            recordStreamStart('audio_l_partner.ogg', Date.now());
                            console.log(`[+] Opened partner raw Opus (L) -> ${p}`);
                        }
                        partnerOpusWriter.writePacket(new Uint8Array(ab));
                        partnerOpusPkts++;
                        if (partnerOpusPkts === 1 || partnerOpusPkts % 250 === 0) {
                            console.log(`[+] Partner raw Opus pkts: ${partnerOpusPkts} (last=${len}B)`);
                        }
                    } catch (e) {
                        if (partnerOpusPkts <= 3) console.log(`[!] opus_decode error: ${e}`);
                    }
                }
            });
        }

        if (pOpusEnc && !DIRECT_FEED) {
            console.log(`[+] Hooking liborca.so!opus_encode (mic raw Opus -> Right .ogg) in PID=${Process.id}`);
            Interceptor.attach(pOpusEnc, {
                onEnter(args) {
                    this.encKey = args[0].toString();
                    this.outPtr = args[3];
                    this.maxBytes = args[4].toInt32();
                },
                onLeave(retval) {
                    try {
                        const len = retval.toInt32();
                        diagFingerprint('opus_encode', this.context, this.threadId, this.outPtr, len);
                        if (!this.outPtr || this.outPtr.isNull() || len <= 0 || len > this.maxBytes || len > 4000) return;
                        if (!primaryEncPtr) {
                            primaryEncPtr = this.encKey;
                            console.log(`[+] Locked primary OpusEncoder ${this.encKey}`);
                        } else if (primaryEncPtr !== this.encKey) {
                            return;
                        }
                        const ab = this.outPtr.readByteArray(len);
                        if (!ab) return;
                        if (!micOpusWriter) {
                            const p = `${ACTIVE_DIR}/audio_r_mic.ogg`;
                            micOpusWriter = createOggOpusWriter(p, 1);
                            recordStreamStart('audio_r_mic.ogg', Date.now());
                            console.log(`[+] Opened mic raw Opus (R) -> ${p}`);
                        }
                        micOpusWriter.writePacket(new Uint8Array(ab));
                        micOpusPkts++;
                        if (micOpusPkts === 1 || micOpusPkts % 250 === 0) {
                            console.log(`[+] Mic raw Opus pkts: ${micOpusPkts} (last=${len}B)`);
                        }
                    } catch (e) {
                        if (micOpusPkts <= 3) console.log(`[!] opus_encode error: ${e}`);
                    }
                }
            });
        }

        // Helper for JNI direct buffer address
        function getDirectBufPtr(jniEnvPtr, jByteBuf) {
            try {
                if (typeof Java !== 'undefined' && Java.available) {
                    const p = Java.vm.getEnv().getDirectBufferAddress(jByteBuf);
                    if (p && !p.isNull()) return p;
                }
            } catch (e) {}
            try {
                const fnTable = jniEnvPtr.readPointer();
                const pGetAddr = fnTable.add(230 * Process.pointerSize).readPointer();
                const fnGetAddr = new NativeFunction(pGetAddr, 'pointer', ['pointer', 'pointer']);
                return fnGetAddr(jniEnvPtr, jByteBuf);
            } catch (e) {}
            return ptr(0);
        }

        // Partner PCM fallback ONLY if liborca.so!opus_decode is absent (uses live FIFO, no disk bloat)
        if (!pOpusDec) {
            const playoutBufs = new Map();
            let playoutFifo = null;
            const pCachePlayout = mod.findExportByName('Java_org_webrtc_audio_WebRtcAudioTrackJni_nativeCacheDirectBufferAddress');
            const pGetPlayout = mod.findExportByName('Java_org_webrtc_audio_WebRtcAudioTrackJni_nativeGetPlayoutData');
            if (pCachePlayout && pGetPlayout) {
                console.log(`[+] Hooking WebRtcAudioTrackJni (partner FIFO fallback -> Left) in PID=${Process.id}`);
                Interceptor.attach(pCachePlayout, {
                    onEnter(args) {
                        try {
                            const bufPtr = getDirectBufPtr(args[0], args[2]);
                            if (!bufPtr.isNull()) playoutBufs.set(args[3].toString(), bufPtr);
                        } catch (e) {}
                    }
                });
                Interceptor.attach(pGetPlayout, {
                    onEnter(args) {
                        this.bytes = args[2].toInt32();
                        this.nativePtr = args[3].toString();
                    },
                    onLeave() {
                        try {
                            if (this.bytes <= 0 || this.bytes > 65536) return;
                            const bufPtr = playoutBufs.get(this.nativePtr);
                            if (!bufPtr || bufPtr.isNull()) return;
                            if (!playoutFifo) playoutFifo = createAudioFifoWriter('audio_l_partner');
                            playoutFifo.write(bufPtr, this.bytes);
                        } catch (e) {}
                    }
                });
            }
        }

        // Direct mic PCM via live FIFO (no .pcm disk bloat) when DIRECT_FEED=true or opus_encode missing
        if (DIRECT_FEED || !pOpusEnc) {
            const recordBufs = new Map();
            let recordFifo = null;
            const pCacheRecord = mod.findExportByName('Java_org_webrtc_audio_WebRtcAudioRecordJni_nativeCacheDirectBufferAddress');
            const pDataRecorded = mod.findExportByName('Java_org_webrtc_audio_WebRtcAudioRecordJni_nativeDataIsRecorded');
            if (pCacheRecord && pDataRecorded) {
                console.log(`[+] Hooking WebRtcAudioRecordJni (direct mic live FIFO -> Right) in PID=${Process.id}`);
                Interceptor.attach(pCacheRecord, {
                    onEnter(args) {
                        try {
                            const bufPtr = getDirectBufPtr(args[0], args[2]);
                            if (!bufPtr.isNull()) recordBufs.set(args[3].toString(), bufPtr);
                        } catch (e) {}
                    }
                });
                Interceptor.attach(pDataRecorded, {
                    onEnter(args) {
                        try {
                            const bytes = args[2].toInt32();
                            if (bytes <= 0 || bytes > 65536) return;
                            const bufPtr = recordBufs.get(args[3].toString());
                            if (!bufPtr || bufPtr.isNull()) return;
                            if (!recordFifo) recordFifo = createAudioFifoWriter('audio_r_mic');
                            recordFifo.write(bufPtr, bytes);
                        } catch (e) {}
                    }
                });
            }
        }
    })();
}
