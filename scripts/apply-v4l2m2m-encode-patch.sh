#!/usr/bin/env bash
# Enable the V4L2 M2M encoder (h264_v4l2m2m) in RustDesk's bundled FFmpeg + hwcodec,
# and make the resulting H.264 stream usable by the client:
#   * enable v4l2-m2m + h264_v4l2m2m encoder in FFmpeg
#   * register the encoder in hwcodec and skip its synthetic probe
#   * treat it as a buffered encoder (latency_free=false, more warmup retries)
#   * retry on empty packets and merge SPS/PPS-only packets into the next frame
set -euo pipefail

RUSTDESK_DIR="${1:-rustdesk}"
HWCODEC_COMMIT="778df1f99597722473b29443bac22ae6c23946fe"

cd "$RUSTDESK_DIR"

echo "==> [1/4] FFmpeg portfile: enable v4l2-m2m + h264_v4l2m2m encoder"
python3 - <<'PY'
from pathlib import Path

p = Path('res/vcpkg/ffmpeg/portfile.cmake')
s = p.read_text()

if '--disable-v4l2-m2m' in s:
    s = s.replace('--disable-v4l2-m2m \\\n', '--enable-v4l2-m2m \\\n', 1)
elif '--enable-v4l2-m2m' not in s:
    raise SystemExit('v4l2-m2m flag not found in portfile.cmake')

if 'h264_v4l2m2m' not in s:
    needle = '--enable-encoder=h264_vaapi \\\n'
    if needle not in s:
        raise SystemExit('vaapi encoder insertion point not found')
    s = s.replace(needle, needle + '--enable-encoder=h264_v4l2m2m \\\n', 1)

p.write_text(s)
print('   portfile.cmake patched')
PY

echo "==> [2/4] hwcodec: register h264_v4l2m2m and skip its synthetic probe"
rm -rf hwcodec-local
git clone --recursive https://github.com/rustdesk-org/hwcodec.git hwcodec-local
git -C hwcodec-local checkout "$HWCODEC_COMMIT"
git -C hwcodec-local submodule update --init --recursive

python3 - <<'PY'
from pathlib import Path

p = Path('hwcodec-local/src/ffmpeg_ram/encode.rs')
s = p.read_text()

# 1) register the encoder
marker = '''            #[cfg(target_os = "linux")]
            {
                codecs.push(CodecInfo {
                    name: "h264_vaapi".to_owned(),'''

insert = '''            #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
            {
                codecs.push(CodecInfo {
                    name: "h264_v4l2m2m".to_owned(),
                    format: H264,
                    priority: Priority::Best as _,
                    ..Default::default()
                });
            }
'''

if 'h264_v4l2m2m' not in s:
    if marker not in s:
        raise SystemExit('hwcodec encode.rs insertion point not found')
    s = s.replace(marker, insert + marker, 1)

# 2) skip the synthetic encode probe for v4l2m2m (it is buffered, first call returns nothing)
old = '''                match Encoder::new(c) {
                    Ok(mut encoder) => {
                        debug!("Encoder {} created successfully", codec.name);
                        let mut passed = false;'''

new = '''                match Encoder::new(c) {
                    Ok(mut encoder) => {
                        debug!("Encoder {} created successfully", codec.name);
                        if codec.name.ends_with("_v4l2m2m") {
                            debug!(
                                "Accepting {} after successful device init; skipping synthetic encode probe",
                                codec.name
                            );
                            res.push(codec);
                            continue;
                        }
                        let mut passed = false;'''

if 'skipping synthetic encode probe' not in s:
    if old not in s:
        raise SystemExit('hwcodec encode validation insertion point not found')
    s = s.replace(old, new, 1)

p.write_text(s)
print('   hwcodec encode.rs patched')
PY

echo "==> [3/4] RustDesk: buffered-encoder handling, NAL merge, diagnostics"
python3 - <<'PY'
from pathlib import Path

p = Path('libs/scrap/src/common/hwcodec.rs')
s = p.read_text()

# 3a) latency_free: v4l2m2m is a buffered encoder
old = '''    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }'''
new = '''    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox", "v4l2m2m"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }'''
if 'v4l2m2m' not in s.split('fn latency_free')[1][:400]:
    if old not in s:
        raise SystemExit('latency_free block not found')
    s = s.replace(old, new, 1)

# 3b) encode_to_message: warmup retries + merge SPS/PPS-only packets into next frame
old_fn = '''    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        for frame in self
            .encode(input.yuv()?, ms)
            .with_context(|| "Failed to encode")?
        {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }'''

new_fn = '''    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        let yuv = input.yuv()?;
        // Buffered hardware encoders (V4L2 M2M) return no packet while the pipeline
        // fills up; feed the frame again until output appears.
        let mut attempts = 0;
        let encoded = loop {
            let out = self.encode(yuv, ms).with_context(|| "Failed to encode")?;
            if !out.is_empty() || attempts >= 4 {
                break out;
            }
            attempts += 1;
        };
        // The encoder emits a parameter-set-only packet (SPS/PPS) before the first
        // picture. Clients cannot decode that as a frame, so hold it and prepend it
        // to the next frame that actually contains slice data.
        static PENDING_PARAMS: std::sync::Mutex<Vec<u8>> = std::sync::Mutex::new(Vec::new());
        let mut pending = PENDING_PARAMS.lock().unwrap();
        for frame in encoded {
            let mut data = frame.data;
            let mut has_vcl = false;
            let mut i = 0usize;
            while i + 3 < data.len() {
                if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
                    let t = data[i + 3] & 0x1f;
                    if (1..=5).contains(&t) {
                        has_vcl = true;
                        break;
                    }
                    i += 3;
                } else if i + 4 < data.len()
                    && data[i] == 0
                    && data[i + 1] == 0
                    && data[i + 2] == 0
                    && data[i + 3] == 1
                {
                    let t = data[i + 4] & 0x1f;
                    if (1..=5).contains(&t) {
                        has_vcl = true;
                        break;
                    }
                    i += 4;
                } else {
                    i += 1;
                }
            }
            if !has_vcl {
                pending.extend_from_slice(&data);
                continue;
            }
            if !pending.is_empty() {
                let mut merged = std::mem::take(&mut *pending);
                merged.extend_from_slice(&data);
                data = merged;
            }
            frames.push(EncodedVideoFrame {
                data: Bytes::from(data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }'''

if 'merge SPS/PPS-only packets' not in s:
    if old_fn not in s:
        raise SystemExit('encode_to_message block not found')
    s = s.replace(old_fn, new_fn, 1)

# 3c) diagnostics
marker = '''        if frames.len() > 0 {'''
diag = '''        if self.config.name.contains("v4l2m2m") {
            use std::io::Write;
            static DUMPED: std::sync::atomic::AtomicUsize =
                std::sync::atomic::AtomicUsize::new(0);
            let n = DUMPED.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            if n < 10 {
                log::info!(
                    "H264DUMP #{} frames={} keys={:?} sizes={:?}",
                    n,
                    frames.len(),
                    frames.iter().map(|f| f.key).collect::<Vec<_>>(),
                    frames.iter().map(|f| f.data.len()).collect::<Vec<_>>()
                );
                if let Ok(mut f) = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open("/tmp/h264dump.bin")
                {
                    for fr in &frames {
                        let _ = f.write_all(&fr.data);
                    }
                }
            }
        }

        if frames.len() > 0 {'''
if 'H264DUMP' not in s:
    if marker not in s:
        raise SystemExit('frames.len marker not found')
    s = s.replace(marker, diag, 1)

p.write_text(s)
print('   hwcodec.rs patched')
PY

echo "==> [3b/4] RustDesk: allow more warmup retries for hardware encoders"
python3 - <<'PY'
from pathlib import Path

p = Path('src/server/video_service.rs')
s = p.read_text()
old = '''            let max_fail_times = if cfg!(target_os = "android") && encoder.is_hardware() {
                9
            } else {
                3
            };'''
new = '''            let max_fail_times = if encoder.is_hardware() {
                9
            } else {
                3
            };'''
if 'if encoder.is_hardware() {\n                9' not in s:
    if old not in s:
        raise SystemExit('max_fail_times block not found')
    s = s.replace(old, new, 1)
p.write_text(s)
print('   video_service.rs patched')
PY

echo "==> [4/4] point scrap at the patched hwcodec checkout"
python3 - <<'PY'
from pathlib import Path

p = Path('libs/scrap/Cargo.toml')
s = p.read_text()
old = '''[dependencies.hwcodec]
git = "https://github.com/rustdesk-org/hwcodec"
optional = true
'''
new = '''[dependencies.hwcodec]
path = "../../hwcodec-local"
optional = true
'''
if old not in s:
    raise SystemExit('hwcodec dependency block not found in libs/scrap/Cargo.toml')
p.write_text(s.replace(old, new, 1))
print('   Cargo.toml patched')
PY

cargo update -p hwcodec || true

echo '===== PATCH SUMMARY ====='
grep -nE 'v4l2-m2m|h264_v4l2m2m' res/vcpkg/ffmpeg/portfile.cmake || true
grep -nE 'h264_v4l2m2m|skipping synthetic encode probe' hwcodec-local/src/ffmpeg_ram/encode.rs || true
grep -nE 'v4l2m2m|merge SPS/PPS|H264DUMP' libs/scrap/src/common/hwcodec.rs || true
grep -A3 '\[dependencies.hwcodec\]' libs/scrap/Cargo.toml || true
echo "done"
