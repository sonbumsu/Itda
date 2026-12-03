// 브라우저 뷰어의 H.264 → MP4 조각 변환(viewer.html의 MUX 구간)을 진짜 Chrome에서 시험한다.
//
//   B=~/Library/Caches/Itda/build
//   $B/selftest --dump-h264 $B/frames.h264
//   node Tools/mux-test.mjs $B/frames.h264
//
// 640×360 영상 30장을 MediaSource에 넣고, 몇 장을 골라 화면에 그려 밝은 띠의 위치가 맞는지 본다.
import { spawn } from "node:child_process";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const framesPath = process.argv[2];
if (!framesPath) {
  console.error("사용법: node Tools/mux-test.mjs <frames.h264>");
  process.exit(2);
}
const CHROME = process.env.CHROME || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const viewer = readFileSync(join(root, "Mac/Web/viewer.html"), "utf8");
const mux = viewer.slice(viewer.indexOf("// MUX-BEGIN"), viewer.indexOf("// MUX-END"));
const frames = readFileSync(framesPath);

const page = `<!doctype html><meta charset="utf-8"><video id="v" muted playsinline></video>
<canvas id="c" width="640" height="360"></canvas>
<script>
${mux}
const report = (r) => fetch("/result", { method: "POST", body: JSON.stringify(r) });
const once = (t, ev) => new Promise((ok) => t.addEventListener(ev, ok, { once: true }));
async function run() {
  const buf = new Uint8Array(await (await fetch("/frames")).arrayBuffer());
  const dv = new DataView(buf.buffer);
  const frames = [];
  for (let o = 0; o < buf.length;) {
    const len = dv.getUint32(o); o += 4;
    const p = buf.subarray(o, o + len); o += len;
    const key = (p[0] & 1) !== 0, count = p[9];
    let q = 10; const sets = [];
    for (let i = 0; i < count; i++) { const l = (p[q] << 8) | p[q + 1]; q += 2; sets.push(p.subarray(q, q + l)); q += l; }
    frames.push({ key, sets, data: p.subarray(q) });
  }
  const [sps, pps] = frames[0].sets;
  const codec = Mux.codec(sps);
  const type = 'video/mp4; codecs="' + codec + '"';
  const r = { frames: frames.length, firstKey: frames[0].key, codec, supported: MediaSource.isTypeSupported(type) };
  const v = document.getElementById("v"), ctx = document.getElementById("c").getContext("2d", { willReadFrequently: true });
  const ms = new MediaSource();
  v.src = URL.createObjectURL(ms);
  await once(ms, "sourceopen");
  const sb = ms.addSourceBuffer(type);
  sb.addEventListener("error", () => { r.sbError = true; });
  const append = async (seg) => { sb.appendBuffer(seg); await once(sb, "updateend"); };
  await append(Mux.init(640, 360, sps, pps));
  const dur = 1500;
  let t = 0, seq = 0;
  for (const f of frames) { await append(Mux.segment(++seq, t, dur, f.data, f.key)); t += dur; }
  r.buffered = sb.buffered.length ? [sb.buffered.start(0), sb.buffered.end(sb.buffered.length - 1)] : null;
  r.ranges = sb.buffered.length;
  // 몇 장을 골라 그려 보고, 가운데 줄에서 밝은 띠가 시작하는 x를 찾는다. (프레임 i의 띠는 x = 20i)
  r.bands = {};
  for (const k of [0, 10, 29]) {
    v.currentTime = (k + 0.5) * dur / Mux.TIMESCALE;
    await once(v, "seeked");
    ctx.drawImage(v, 0, 0, 640, 360);
    const row = ctx.getImageData(0, 180, 640, 1).data;
    let x = -1;
    for (let i = 0; i < 640; i++) if (row[i * 4] > 180) { x = i; break; }
    r.bands[k] = x;
  }
  r.videoSize = [v.videoWidth, v.videoHeight];
  // 재생도 되는지: 처음으로 돌아가 재생하며 화면에 나온 프레임 수를 센다.
  v.currentTime = 0;
  await once(v, "seeked");
  let shown = 0;
  const count = () => { shown++; if (!v.ended) v.requestVideoFrameCallback(count); };
  v.requestVideoFrameCallback(count);
  await v.play();
  await new Promise((ok) => setTimeout(ok, 1500));
  r.played = shown;
  report(r);
}
run().catch((e) => report({ error: String(e) }));
</script>`;

const profile = mkdtempSync(join(tmpdir(), "itda-mux-"));
let chrome;
const finish = (code) => {
  chrome?.kill();
  server.close();
  try { rmSync(profile, { recursive: true, force: true }); } catch {}
  process.exit(code);
};

const server = createServer((req, res) => {
  if (req.url === "/") { res.setHeader("content-type", "text/html; charset=utf-8"); return res.end(page); }
  if (req.url === "/frames") return res.end(frames);
  if (req.url === "/result") {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      res.end();
      const r = JSON.parse(body);
      console.log(JSON.stringify(r, null, 2));
      const problems = [];
      if (r.error) problems.push(r.error);
      else {
        if (!r.supported) problems.push("코덱을 지원하지 않음");
        if (r.sbError) problems.push("SourceBuffer 오류");
        if (r.ranges !== 1) problems.push(`버퍼 구간이 ${r.ranges}개 (끊김)`);
        if (r.videoSize?.[0] !== 640 || r.videoSize?.[1] !== 360) problems.push("영상 크기");
        for (const [k, x] of Object.entries(r.bands)) if (Math.abs(x - k * 20) > 4) problems.push(`프레임 ${k}: 띠 위치 ${x} (기대 ${k * 20})`);
        if (r.played < 10) problems.push(`재생된 프레임 ${r.played}장`);
      }
      console.log(problems.length ? "❌ " + problems.join(", ") : "✅ Chrome에서 MP4 조각 재생 확인");
      finish(problems.length ? 1 : 0);
    });
    return;
  }
  res.statusCode = 404;
  res.end();
});
server.listen(0, "127.0.0.1", () => {
  const url = `http://127.0.0.1:${server.address().port}/`;
  chrome = spawn(CHROME, ["--headless=new", `--user-data-dir=${profile}`, "--autoplay-policy=no-user-gesture-required",
    "--no-first-run", "--disable-gpu", url], { stdio: "ignore" });
  setTimeout(() => { console.log("❌ 시간 초과"); finish(1); }, 30000);
});
