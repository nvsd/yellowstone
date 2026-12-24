# Geyser Technical Architecture

## 1. Security & Pairing Handshake (TCP `47984`)

1. Each device holds a persistent Ed25519 identity keypair (`~/.geyser/{host,client}_identity.json`) and a `TrustedPeerStore` (`trusted_*.json`).
2. On connection, client and host exchange ephemeral **X25519** public keys, Ed25519 public keys, and 192-bit random nonces (`ClientHello` / `ServerHello`).
3. Both sides compute `shared_secret = X25519(eph_sk, peer_eph_pk)` and `transcript = SHA256("geyser-v1-handshake-transcript" || version || ids || ed_pubs || x_pubs || nonces)`.
4. **First-time pairing**: Client proves knowledge of the host's 6-digit PIN via `HMAC-SHA256(HKDF(shared_secret, transcript, "geyser-pin-auth-key"), "client-pin" || PIN || transcript)` plus an Ed25519 signature over `transcript`. Host verifies in constant time (`std.crypto.ct_eq`), pins client's Ed25519 key, and returns mutual `"host-pin"` HMAC + Ed25519 signature.
5. **Subsequent connections**: Zero-PIN 1-RTT mutual Ed25519 verification over `transcript`.
6. Directional session keys (`client_to_host`, `host_to_client`, `udp_key`) are derived via **HKDF-SHA256**, upgrading TCP to sequential **ChaCha20-Poly1305** and UDP media/input to stateless per-packet **ChaCha20-Poly1305** with authenticated 32B/12B headers as AAD and directional nonce prefixes (`GUD\x01..\x04`).

## 2. Zero-Drop Video Transport & FEC Pipeline (UDP `47985`)

- **32-byte Media Header (`"GM"`)**: `packet_type`, `flags` (`KEYFRAME`, `HDR`, `END_OF_FRAME`, `CODEC_HEVC`, `AUDIO_ADPCM`, `COLOR_FULL_RANGE`), `session_id`, `seq`, `frame_id`, `shard_index`, `data_shards`, `parity_shards`, `payload_len`, `timestamp_us`.
- **Fragmentation**: Encoded Annex-B H.264/HEVC frames are prefixed with a 4-byte original length and split into equal-length `<= 1120B` data shards (fits cleanly inside 1500B Ethernet/Wi-Fi MTU with 32B header + 16B Poly1305 tag + IP/UDP headers).
- **GF(2^8) Cauchy Reed-Solomon FEC**: Computes `parity_shards` systematic parity shards (`+10%` boost automatically on keyframes). Any `k` of `k + m` shards reconstruct the exact original Annex-B frame in `<0.05 ms` via Gauss-Jordan inversion over GF(2^8) (`x^8+x^4+x^3+x^2+1`).
- **Inter-Packet Pacing**: Spreads packets across 60% of the frame interval (`~5 ms` at 120Hz) so large IDR frames never overflow Wi-Fi AP TX queues.
- **Delay-Gradient ABR**: Client tracks inter-arrival delay gradient `(recv_dt - send_dt)` and sequence-gap loss every 200ms, sending encrypted `ClientFeedback` (24B) so the Windows Media Foundation hardware encoder adjusts CBR bitrate live BEFORE bufferbloat causes dropped frames.
- **Socket QoS**: Sets 4 MB `SO_RCVBUF`/`SO_SNDBUF`, `TCP_NODELAY`, and Wi-Fi WMM Video AC_VI (`SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI` on macOS, `IP_TOS = 0xA0` on Windows).

## 3. Low-Latency Input & Audio Pipeline (UDP `47986` / `47985`)

- **Audio**: 48 kHz stereo **Lossless PCM16** (5ms = 960B = 1 UDP packet, 0ms codec latency) or **4:1 IMA-ADPCM** (~384 kbps, 0ms codec latency) into a lock-free CoreAudio HAL float32 ring buffer with smooth drift compensation.
- **Input**: Fixed 32-byte plaintext -> 48-byte authenticated ChaCha20-Poly1305 UDP packets carrying Windows PS/2 hardware scan codes, raw unaccelerated relative mouse deltas, normalized absolute coordinates, hi-res scroll wheel ticks, and packed XInput gamepad snapshots.

## 4. Platform Hardware Pipelines

- **Windows Host (`host/native/win_host.c`)**: DXGI Desktop Duplication (`IDXGIOutputDuplication` + D3D11 + `DXGI_ERROR_ACCESS_LOST` recovery + hardware pointer shape extraction) → Windows Media Foundation Hardware H.264/HEVC MFT (NVENC/AMF/QuickSync via `IMFDXGIDeviceManager`, `CODECAPI_AVLowLatencyMode = TRUE`, `DefaultBPictureCount = 0`) + WASAPI Loopback + `SendInput` + ViGEmBus IOCTL + `ChangeDisplaySettingsExW` aspect-ratio matching with `%LOCALAPPDATA%\Geyser\saved_display.bin` crash recovery.
- **macOS Client (`client/native/*.m`, `Shaders.metal`)**: Apple Silicon `VTDecompressionSession` (`RealTime = true`, H.264/HEVC/HEVC Main10 HDR) → `IOSurface` `CVPixelBuffer` → zero-copy `CVMetalTextureCache` → `CAMetalLayer` (Display P3 / Extended Linear Display P3 EDR + PQ tone mapping + FidelityFX CAS sharpening) + Mach `THREAD_TIME_CONSTRAINT_POLICY` + native AppKit/Cocoa UI.
