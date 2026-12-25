#!/usr/bin/env python3
"""Geyser Observability & A/B Hypothesis Analyzer.

Usage:
  python3 scripts/analyze-telemetry.py
  python3 scripts/analyze-telemetry.py ~/Library/Logs/Geyser/session-123.jsonl
  python3 scripts/analyze-telemetry.py --compare baseline.jsonl experiment.jsonl
"""

import argparse
import json
import os
import sys


def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = int((len(s) - 1) * (p / 100.0))
    return float(s[idx])


def load_session(path):
    start = {}
    end = {}
    ticks = []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            k = obj.get("kind")
            if k in ("session_start", "host_session_start"):
                start = obj
            elif k in ("session_end", "host_session_end"):
                end = obj
            elif k in ("tick", "host_tick"):
                ticks.append(obj)
    return start, ticks, end


def summarize(path):
    start, ticks, end = load_session(path)
    if not ticks:
        return {"path": path, "start": start, "end": end, "ticks": 0}

    def col(key):
        return [float(t[key]) for t in ticks if key in t]

    last = ticks[-1]
    dur_s = (end.get("duration_ms") or last.get("elapsed_ms") or 0) / 1000.0

    # Detect audio underrun correlation with network jitter or decode spikes
    underrun_events = 0
    underrun_with_jitter = 0
    underrun_with_decode = 0
    prev_u = 0
    for t in ticks:
        u = int(t.get("audio_underruns", 0))
        if u > prev_u:
            delta = u - prev_u
            underrun_events += delta
            if float(t.get("jitter_ms", 0)) > 4.0 or float(t.get("rtt_ms", 0)) > 15.0:
                underrun_with_jitter += delta
            if float(t.get("dec_p99_ms", 0)) > 8.0:
                underrun_with_decode += delta
        prev_u = u

    ft_p50 = col("ft_p50_ms")
    ft_p99 = col("ft_p99_ms")
    reasm_p50 = col("reasm_p50_ms")
    reasm_p99 = col("reasm_p99_ms")
    dec_p50 = col("dec_p50_ms")
    dec_p99 = col("dec_p99_ms")
    gpu_ms = col("metal_gpu_ms")
    ane_ms = [v for v in col("ane_fg_ms") if v > 0.0]
    rtt = col("rtt_ms")
    jit = col("jitter_ms")
    host_cap = col("host_cap_ms") or col("capture_ms")
    host_enc = col("host_enc_ms") or col("encode_ms")
    host_pace = col("host_pace_ms") or col("pace_ms")
    aud_buf = col("audio_buf_ms")
    fps = col("fps")
    br = col("bitrate_mbps") or [v / 1000.0 for v in col("bitrate_kbps")]

    return {
        "path": path,
        "start": start,
        "end": end,
        "ticks": len(ticks),
        "is_host_log": (last.get("kind") == "host_tick"),
        "duration_s": dur_s,
        "fps_p50": pct(fps, 50),
        "ft_p50_ms": pct(ft_p50, 50),
        "ft_p99_ms": pct(ft_p99, 95),
        "ft_max_ms": max(col("ft_max_ms") or [0.0]),
        "reasm_p50_ms": pct(reasm_p50, 50),
        "reasm_p99_ms": pct(reasm_p99, 95),
        "dec_p50_ms": pct(dec_p50, 50),
        "dec_p99_ms": pct(dec_p99, 95),
        "gpu_p50_ms": pct(gpu_ms, 50),
        "gpu_p99_ms": pct(gpu_ms, 99),
        "ane_p50_ms": pct(ane_ms, 50),
        "host_cap_p50_ms": pct(host_cap, 50),
        "host_enc_p50_ms": pct(host_enc, 50),
        "host_pace_p50_ms": pct(host_pace, 50),
        "host_max_frame_kb": max([int(t.get("host_max_frame_kb", t.get("max_frame_kb", 0))) for t in ticks] or [0]),
        "host_cap_src": last.get("host_cap_src", last.get("capture_source", "?")),
        "host_aud_src": last.get("host_aud_src", last.get("audio_source", "?")),
        "host_idr_client": int(last.get("host_idr_client", last.get("idr_client", 0))),
        "host_idr_static": int(last.get("host_idr_static", last.get("idr_static", 0))),
        "host_audio_trims": int(last.get("host_audio_trims", last.get("audio_trims", 0))),
        "host_audio_silent": int(last.get("host_audio_silent", last.get("audio_silent_pkts", 0))),
        "host_wgc_fallbacks": int(last.get("host_wgc_fallbacks", last.get("wgc_fallbacks", 0))),
        "rtt_p50_ms": pct(rtt, 50),
        "rtt_p99_ms": pct(rtt, 99),
        "jitter_p95_ms": pct(jit, 95),
        "bitrate_p50_mbps": pct(br, 50),
        "frames_decoded": int(last.get("frames_decoded", last.get("frames_encoded", 0))),
        "frames_dropped": int(last.get("frames_dropped", 0)),
        "fec_recovered": int(last.get("fec_recovered", 0)),
        "idr_requests": int(last.get("idr_requests", 0)),
        "present_count": int(last.get("present_count", 0)),
        "present_skips": int(last.get("present_skips", 0)),
        "ane_interp": int(last.get("ane_fg_interp", 0)),
        "ane_bypass": int(last.get("ane_fg_bypass", 0)),
        "ane_errors": int(last.get("ane_fg_errors", 0)),
        "audio_buf_p50_ms": pct(aud_buf, 50),
        "audio_buf_min_ms": min(aud_buf or [0.0]),
        "audio_cb_frames": int(last.get("audio_cb_frames", 0)),
        "audio_underruns": int(last.get("audio_underruns", 0)),
        "audio_overruns": int(last.get("audio_overruns", 0)),
        "audio_fec_emitted": int(last.get("audio_fec_emitted", 0)),
        "audio_fec_recovered": int(last.get("audio_fec_recovered", 0)),
        "audio_fec_dropped": int(last.get("audio_fec_dropped", 0)),
        "underrun_with_jitter": underrun_with_jitter,
        "underrun_with_decode": underrun_with_decode,
        "in_pushed": int(last.get("in_pushed", 0)),
        "in_dropped": int(last.get("in_dropped", 0)),
        "awdl_up_pct": (100.0 * sum(1 for t in ticks if t.get("awdl_up")) / len(ticks)) if ticks else 0.0,
        "awdl_running_pct": (100.0 * sum(1 for t in ticks if t.get("awdl_running")) / len(ticks)) if ticks else 0.0,
        "awdl_suppressed": bool(last.get("awdl_suppressed", False)),
        "awdl_sudo_err": any(bool(t.get("awdl_sudo_err", False)) for t in ticks),
        "awdl_redowns": int(last.get("awdl_redowns", 0)),
        "awdl_tracked": any("awdl_up" in t for t in ticks),
        "thermal_max": max([int(t.get("thermal", 0)) for t in ticks] or [0]),
    }


def print_report(s):
    st = s["start"]
    print("=== Geyser Session Report ===")
    print("File:     %s" % s["path"])
    if st:
        print(
            "Stream:   %sx%s @ %sHz (%s, HDR=%s) | macOS %s | MetalFX=%s ANE-FG=%s"
            % (
                st.get("width", "?"),
                st.get("height", "?"),
                st.get("target_fps", "?"),
                st.get("codec", "?"),
                st.get("hdr", False),
                st.get("macos", "?"),
                st.get("metalfx_enabled", "?"),
                st.get("ane_fg_enabled", "?"),
            )
        )
    if s["ticks"] == 0:
        print("No telemetry ticks recorded yet.")
        return

    print("Duration: %.1fs (%d ticks)\n" % (s["duration_s"], s["ticks"]))
    print("Video & Pipeline:")
    print("  FPS (p50):       %.1f fps | Decoded: %d | Dropped: %d | IDR reqs: %d" % (
        s["fps_p50"], s["frames_decoded"], s["frames_dropped"], s["idr_requests"]))
    print("  Frametime:       p50=%.2fms  p99=%.2fms  max=%.2fms" % (
        s["ft_p50_ms"], s["ft_p99_ms"], s["ft_max_ms"]))
    print("  VT Decode:       p50=%.2fms  p99=%.2fms | Reassembly wait: p50=%.2fms  p99=%.2fms" % (
        s["dec_p50_ms"], s["dec_p99_ms"], s["reasm_p50_ms"], s["reasm_p99_ms"]))
    print("  Metal GPU:       p50=%.2fms  p99=%.2fms | Presents: %d (idle skips: %d)" % (
        s["gpu_p50_ms"], s["gpu_p99_ms"], s["present_count"], s["present_skips"]))
    print("  ANE Frame-Gen:   interp=%d  bypass=%d  errors=%d  p50=%.2fms" % (
        s["ane_interp"], s["ane_bypass"], s["ane_errors"], s["ane_p50_ms"]))
    est_e2e = (
        s["host_cap_p50_ms"]
        + s["host_enc_p50_ms"]
        + s["host_pace_p50_ms"]
        + (s["rtt_p50_ms"] * 0.5)
        + s["reasm_p50_ms"]
        + s["dec_p50_ms"]
        + s["gpu_p50_ms"]
    )
    print("\nNetwork & Host (%s capture / %s audio):" % (s["host_cap_src"], s["host_aud_src"]))
    print("  Host Pipeline:   cap=%.2fms  enc=%.2fms  pace=%.2fms | peak frame=%d KB | IDRs: client=%d static=%d | WGC fallbacks=%d" % (
        s["host_cap_p50_ms"], s["host_enc_p50_ms"], s["host_pace_p50_ms"],
        s["host_max_frame_kb"], s["host_idr_client"], s["host_idr_static"], s["host_wgc_fallbacks"]))
    print("  Est. Stage E2E:  %.2fms (cap + enc + pace + RTT/2 + reasm + dec + GPU)" % est_e2e)
    print("  Bitrate / FEC:   Bitrate p50=%.1f Mbps | Video FEC recovered=%d" % (
        s["bitrate_p50_mbps"], s["fec_recovered"]))
    print("  RTT / Jitter:    RTT p50=%.2fms  p99=%.2fms | Jitter p95=%.2fms" % (
        s["rtt_p50_ms"], s["rtt_p99_ms"], s["jitter_p95_ms"]))
    if s["awdl_tracked"]:
        print("  AWDL (awdl0):    UP=%.0f%% (RUNNING=%.0f%%) | suppressed=%s | re-downs=%d | sudo_err=%s" % (
            s["awdl_up_pct"], s["awdl_running_pct"], s["awdl_suppressed"],
            s["awdl_redowns"], s["awdl_sudo_err"]))
    print("\nAudio & Input & Thermals:")
    print("  Audio Buffer:    p50=%.1fms  min=%.1fms | cb=%d frames | underruns=%d  overruns=%d" % (
        s["audio_buf_p50_ms"], s["audio_buf_min_ms"], s["audio_cb_frames"],
        s["audio_underruns"], s["audio_overruns"]))
    print("  Audio XOR FEC:   emitted=%d  recovered=%d  dropped=%d | Host trims=%d  silent=%d" % (
        s["audio_fec_emitted"], s["audio_fec_recovered"], s["audio_fec_dropped"],
        s["host_audio_trims"], s["host_audio_silent"]))
    print("  Input / Thermal: pushed=%d  dropped=%d | max thermalState=%d" % (
        s["in_pushed"], s["in_dropped"], s["thermal_max"]))

    # Automated diagnostic hypotheses
    findings = []
    if s["audio_underruns"] > 0 or s["audio_fec_dropped"] > 0 or s["host_audio_trims"] > 0:
        findings.append(
            "AUDIO: Mac underruns=%d (jitter=%d, decode=%d) | Wi-Fi audio FEC dropped=%d (recovered=%d) | Windows host trims=%d"
            % (
                s["audio_underruns"], s["underrun_with_jitter"], s["underrun_with_decode"],
                s["audio_fec_dropped"], s["audio_fec_recovered"], s["host_audio_trims"],
            )
        )
    if s["host_wgc_fallbacks"] > 0:
        findings.append("HOST CAPTURE: Single-App WGC fell back to DXGI %d time(s) (exclusive fullscreen or minimized)." % s["host_wgc_fallbacks"])
    if s["rtt_p99_ms"] > 20.0 or s["jitter_p95_ms"] > 5.0:
        findings.append("NETWORK: High tail latency (RTT p99=%.1fms, jitter p95=%.1fms) — check Wi-Fi/AWDL or AP channel." % (
            s["rtt_p99_ms"], s["jitter_p95_ms"]))
    if s["awdl_tracked"] and s["awdl_up_pct"] > 5.0:
        if s["awdl_sudo_err"]:
            findings.append("AWDL: awdl0 was UP for %.0f%% of session (passwordless sudo not configured for /sbin/ifconfig awdl0)." % s["awdl_up_pct"])
        else:
            findings.append("AWDL: awdl0 was UP for %.0f%% of session (re-downs=%d) — AirDrop/AirPlay radio-hops may cause spikes." % (
                s["awdl_up_pct"], s["awdl_redowns"]))
    if s["frames_dropped"] > 0:
        findings.append("VIDEO: %d dropped frames (%d IDR requests)." % (s["frames_dropped"], s["idr_requests"]))
    if s["ane_errors"] > 0:
        findings.append("ANE: %d frame-gen errors — consider toggling ANE FG off (Opt+Cmd+I)." % s["ane_errors"])
    if s["thermal_max"] >= 2:
        findings.append("THERMAL: macOS reached thermalState=%d (Serious/Critical)." % s["thermal_max"])

    print("\nDiagnostics:")
    if not findings:
        print("  All subsystems nominal (0 drops, 0 audio underruns, clean tail latency).")
    else:
        for f in findings:
            print("  - %s" % f)


def print_compare(a, b):
    metrics = [
        ("FPS (p50)", "fps_p50", "higher"),
        ("Frametime p50 (ms)", "ft_p50_ms", "lower"),
        ("Frametime p99 (ms)", "ft_p99_ms", "lower"),
        ("VT Decode p50 (ms)", "dec_p50_ms", "lower"),
        ("Metal GPU p50 (ms)", "gpu_p50_ms", "lower"),
        ("RTT p99 (ms)", "rtt_p99_ms", "lower"),
        ("Jitter p95 (ms)", "jitter_p95_ms", "lower"),
        ("Audio Buf p50 (ms)", "audio_buf_p50_ms", "neutral"),
        ("Audio Underruns", "audio_underruns", "lower"),
        ("Frames Dropped", "frames_dropped", "lower"),
        ("ANE Interpolated", "ane_interp", "neutral"),
    ]
    print("=== A/B Experiment Comparison ===")
    print("Baseline:   %s" % a["path"])
    print("Experiment: %s\n" % b["path"])
    print("%-22s %12s %12s %12s" % ("Metric", "Baseline", "Experiment", "Delta"))
    print("-" * 62)
    for label, key, _ in metrics:
        va = float(a.get(key, 0.0))
        vb = float(b.get(key, 0.0))
        diff = vb - va
        pct_str = ("%+.1f%%" % ((diff / va) * 100.0)) if abs(va) > 1e-6 else ("%+.2f" % diff)
        print("%-22s %12.2f %12.2f %12s" % (label, va, vb, pct_str))


def main():
    ap = argparse.ArgumentParser(description="Analyze Geyser JSONL telemetry logs")
    ap.add_argument("file", nargs="?", help="Path to session JSONL (default: ~/Library/Logs/Geyser/latest.jsonl)")
    ap.add_argument("--compare", nargs=2, metavar=("BASE", "EXP"), help="Compare two session JSONL files")
    args = ap.parse_args()

    if args.compare:
        sa = summarize(args.compare[0])
        sb = summarize(args.compare[1])
        print_compare(sa, sb)
        return

    path = args.file or os.path.expanduser("~/Library/Logs/Geyser/latest.jsonl")
    if not os.path.exists(path):
        print("Telemetry log not found: %s" % path, file=sys.stderr)
        sys.exit(1)
    print_report(summarize(path))


if __name__ == "__main__":
    main()
