#!/usr/bin/env bash
# Enable the V4L2 M2M *encoder* (h264_v4l2m2m) in RustDesk's bundled FFmpeg and hwcodec.
# Derived from freezed23/rustdesk-v4l2-arm64, which only patches the decoder path.
set -euo pipefail

RUSTDESK_DIR="${1:-rustdesk}"
HWCODEC_COMMIT="778df1f99597722473b29443bac22ae6c23946fe"

cd "$RUSTDESK_DIR"

echo "==> [1/4] FFmpeg portfile: enable v4l2-m2m framework + h264_v4l2m2m encoder"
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

echo "==> [2/4] hwcodec: register h264_v4l2m2m as a Linux/aarch64 encoder"
rm -rf hwcodec-local
git clone --recursive https://github.com/rustdesk-org/hwcodec.git hwcodec-local
git -C hwcodec-local checkout "$HWCODEC_COMMIT"
git -C hwcodec-local submodule update --init --recursive

python3 - <<'PY'
from pathlib import Path

p = Path('hwcodec-local/src/ffmpeg_ram/encode.rs')
s = p.read_text()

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

p.write_text(s)
print('   encode.rs patched')
PY

echo "==> [2b/4] hwcodec: accept v4l2m2m without the synthetic encode probe"
python3 - <<'PY'
from pathlib import Path

p = Path('hwcodec-local/src/ffmpeg_ram/encode.rs')
s = p.read_text()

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
print('   encode.rs validation patched')
PY

echo "==> [2c/4] RustDesk: treat v4l2m2m as a buffered encoder (tolerate warmup frames)"
python3 - <<'PY'
from pathlib import Path

# 1) latency_free(): v4l2m2m is NOT latency free -> RustDesk retries instead of switching
p = Path('libs/scrap/src/common/hwcodec.rs')
s = p.read_text()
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
p.write_text(s)
print('   hwcodec.rs latency_free patched')

# 2) give hardware encoders more warmup retries before switching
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
print('   video_service.rs max_fail_times patched')
PY
echo "==> [2d/4] RustDesk: retry buffered encoder until a packet comes out"
python3 - <<'PY'
from pathlib import Path

p = Path('libs/scrap/src/common/hwcodec.rs')
s = p.read_text()

old = '''    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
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

new = '''    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        let yuv = input.yuv()?;
        // Buffered hardware encoders (V4L2 M2M) return no packet on the first frames
        // while the pipeline fills up; feed the frame again until output appears.
        let mut attempts = 0;
        loop {
            let encoded = self.encode(yuv, ms).with_context(|| "Failed to encode")?;
            if !encoded.is_empty() {
                for frame in encoded {
                    frames.push(EncodedVideoFrame {
                        data: Bytes::from(frame.data),
                        pts: frame.pts,
                        key: frame.key == 1,
                        ..Default::default()
                    });
                }
                break;
            }
            attempts += 1;
            if attempts >= 4 {
                break;
            }
        }'''

if 'feed the frame again until output appears' not in s:
    if old not in s:
        raise SystemExit('encode_to_message block not found')
    s = s.replace(old, new, 1)
p.write_text(s)
print('   hwcodec.rs encode_to_message warmup patched')
PY
echo "==> [2e/4] diagnostics: dump first frames + key flags"
python3 - <<'PY'
from pathlib import Path

p = Path('libs/scrap/src/common/hwcodec.rs')
s = p.read_text()

marker = '''        if frames.len() > 0 {'''
insert = '''        if self.config.name.contains("v4l2m2m") {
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
    s = s.replace(marker, insert, 1)
p.write_text(s)
print('   diagnostics patched')
PY
echo "==> [3/4] point RustDesk's scrap crate at the patched hwcodec checkout"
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

echo "==> [4/4] refresh lockfile so the local hwcodec is used"
cargo update -p hwcodec || true

echo '===== V4L2M2M ENCODE PATCH SUMMARY ====='
grep -nE 'v4l2-m2m|h264_v4l2m2m' res/vcpkg/ffmpeg/portfile.cmake || true
grep -nE 'h264_v4l2m2m' hwcodec-local/src/ffmpeg_ram/encode.rs || true
grep -A3 '\[dependencies.hwcodec\]' libs/scrap/Cargo.toml || true
echo "done"
