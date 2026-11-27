# Helix fixed-point MP3 decoder: test report for the Raspberry Pi Pico 2 (RP2350)

Upstream: <https://github.com/nicholasshort/libhelix-mp3> @ `3a231e6` ("Porting to STM32F4").
Branch `fixes-and-tests` adds 9 fix commits on top of that commit (one per bug below), then one
commit with the test harness and scripts. Test vectors and outputs are generated, not committed. Everything was measured on this box on 2026-11-27. The
numbers below come from `out/summary.txt`, written by `./run_tests.sh`.

## How to run

```
./run_tests.sh                                # full run, about 3 min (120 s libFuzzer)
FUZZ_SECS=30 FLIP_ITERS=500 ./run_tests.sh    # quick run
make host | arm | rv32 | fuzz | all           # builds only, output in build/ (rebuildable)
./test/gen_vectors.sh                         # regenerate vectors/ (ffmpeg + LAME 3.100)
python3 test/run_suite.py [decoder]           # accuracy table only
```

| File | Purpose |
|---|---|
| `test/decode.c` | CLI harness (MP3FindSyncWord / MP3Decode / MP3GetLastFrameInfo). Writes WAV or raw output and skips ID3v2 tags. The input buffer is malloc'd at the exact file size so ASan catches over-reads. The same file builds for host, Cortex-M33 and RISC-V. |
| `test/run_suite.py` | Decodes each file with Helix and with ffmpeg's float decoder (`mp3float`, gapless trimming off via `-flags2 +skip_manual`), aligns them by FFT cross-correlation, then reports SNR, RMS error, max error, L/R swap and the FFT peak |
| `test/flipfuzz.py`, `test/fuzz_mp3.c` | Byte-flip mutation fuzzer and libFuzzer target |
| `test/arm/startup_m33.c`, `an505.ld` | Bare-metal M33 startup for QEMU mps2-an505: semihosting, FPU on, SysTick timer, stack painting |
| `test/rv32/timer_rv32.c` | `minstret` instruction counter and stack painting for RISC-V |
| `test/regress/` | libFuzzer crash reproducers (one per bug class, ~17 KB total), re-run under ASan+UBSan by `run_tests.sh` |

## Build configurations

* **Host:** x86-64, gcc 14.2, `-O2`, using the portable C path (patch 0001). Extra variants:
  ASan+UBSan, UBSan census, `-fwrapv`, original CLZ loop (`-DHELIX_LEGACY_CLZ`), and clang 19 libFuzzer.
* **Cortex-M33:** `arm-none-eabi-gcc 14.2.1 -mcpu=cortex-m33 -mthumb -mfloat-abi=hard -mfpu=fpv5-sp-d16 -O2 -DARM`,
  run on `qemu-system-arm 10.0 -M mps2-an505 -icount shift=0` with semihosting file I/O.
* **RISC-V (Hazard3):** `riscv64-unknown-elf-gcc 14.2 -march=rv32imac_zicsr_zifencei_zba_zbb_zbs -mabi=ilp32 -O2` with picolibc,
  run on `qemu-system-riscv32 -M virt -icount shift=0`. Plain `rv32imac` (no Zbb) also compiles. In that build CLZ becomes a libgcc `__clzsi2` call.

## Results

### Accuracy vs ffmpeg mp3float (host build; the Arm and RISC-V builds are bit-exact with it)

Pass thresholds, applied per channel:
* **SNR ≥ 60 dB**, the threshold from the brief. All signals are about −6 dBFS, and noise is about −19 dBFS RMS.
* **RMS error ≤ −77.0 dBFS.** This is ISO/IEC 11172-4 "limited accuracy": RMS < 2⁻¹¹/√12 of full scale. It is the meaningful bar for a 16-bit decoder.
* ISO "full accuracy" (RMS < 2⁻¹⁵/√12 = −101.1 dBFS and max error ≤ 2 LSB) is reported for information only. Rounding to 16 bits alone gives about −101.1 dBFS, so a 16-bit decoder can only just touch that line. The `ideal16` column shows the error of ffmpeg's float output rounded to 16 bits, as a floor.
* For L/R vectors, each channel must match its own reference at least 20 dB better than the other channel's.
* For sine vectors, the FFT peak must be within 2 bins of the generated tone.
* For silence, every output sample must be ≤ 1 LSB.

```
vector                 res  frames errs  lag  SNR dB L/R   RMS err dBFS    ideal16 maxLSB    notes
m1_44k_128_js_sine     PASS  194    0   1152 91.2 / 91.2  -100.7 / -100.7 -101.1  1.0 / 1.0 peak=1000.07 Hz
m1_48k_192_st_sine     PASS  211    0   1152 91.9 / 91.9  -101.3 / -101.3 -101.5  1.1 / 1.1 peak=1000.0
m1_44k_320_js_sweep    PASS  194    0   1152 91.6 / 91.6  -100.7 / -100.7 -101.1  1.3 / 1.3
m1_44k_vbr_noise       PASS  194    0   1152 82.0 / 82.0  -100.8 / -100.8 -101.1  1.0 / 1.0
m1_44k_vbr_trans       PASS  194    0   1152 87.5 / 87.5  -100.8 / -100.8 -101.1  1.2 / 1.3  (transients -> short blocks)
m1_44k_192_st_lr       PASS  194    0   1152 91.4 / 91.3  -100.7 / -100.6 -101.1  1.0 / 1.0 peak=439.94/1000.07 swapSNR=-3/-3
m1_44k_128_js_lr       PASS  194    0   1152 91.2 / 91.2  -100.7 / -100.7 -101.1  0.9 / 1.0 peak=439.94/1000.07 swapSNR=-3/-3
m1_44k_128_dual_lr     PASS  194    0   1152 91.2 / 91.2  -100.7 / -100.7 -101.1  0.9 / 1.0 peak=439.94/1000.07 swapSNR=-3/-3
m1_44k_128_mono_sine   PASS  194    0   1152 91.1         -100.6          -101.1  1.1       peak=1000.07
m1_44k_128_silence     PASS  194    0      0 (exact zero output)
m1_44k_256_st_noise    PASS  194    0   1152 82.0 / 82.0  -100.8 / -100.8 -101.1  1.1 / 1.1
m2_22k_64_js_sine      PASS  195    0    576 91.2 / 91.2  -100.7 / -100.7 -101.1  1.1 / 1.1 peak=1000.05
m2_24k_vbr_sweep       PASS  212    0    576 91.7 / 91.7  -100.8 / -100.8 -101.1  1.0 / 1.0
m2_24k_32_mono_sine    PASS  211    0      0 91.6         -101.1          -101.4  1.0       peak=1000.0
m25_8k_16_mono_sine    PASS   72    0      0 93.6         -103.2          -103.4  0.9       peak=1000.0   (needs patch 0003)
m25_11k_32_st_lr       PASS   99    0    576 91.1 / 91.0  -100.7 / -100.6 -101.1  1.0 / 1.1 peak=300/700 swapSNR=-3/-3 (0003)
m25_11k_24_js_sine     PASS   98    0      0 91.1 / 91.1  -100.7 / -100.7 -101.1  0.9 / 0.9 peak=1000.0   (needs patch 0003)
m1_44k_128_id3v2_sine  PASS  194    0   1152 same as js_sine (64 KiB ID3v2 tag, skipped by harness)
bad_truncated          PASS  116    0   1152 prefix bit-exact with the full file, 91.2 dB on the decoded part
```
Summary: about 91 dB SNR on −6 dBFS signals, and the error floor sits 0.2–0.4 dB above ideal
16-bit rounding. Max error is 0.9–1.3 LSB. Every vector meets ISO limited accuracy with about 24 dB
to spare, and 4 of them also meet full accuracy. L/R are never swapped, and tones land on the
right FFT bin. `lag` is the alignment offset: 1152 or 576 is the LAME Info frame, which Helix
decodes as one frame of silence and ffmpeg drops.

**ID3v2 note:** when the tag is *not* skipped (`--no-id3`), the 64 KiB cover art produces false
syncs. The harness locks onto a bogus 11.025 kHz mono "stream" and drops all 194 real frames.
Helix has no ID3 handling, so **a Pico player must skip ID3v2 itself** (see `id3v2_size()` in `test/decode.c`).

### Other checks (all PASS)
| Check | Result |
|---|---|
| CLZ patch (`__builtin_clz`) vs original loop, host and Arm | 23/23 vectors bit-identical |
| `-fwrapv` build vs normal | 23/23 bit-identical |
| Fixes 3–9 vs upstream (with only fix 1, the portable C path, applied), valid MPEG-1/2 | 15/15 bit-identical, so the fixes don't change valid output |
| ASan + UBSan (gating) on all vectors, with and without ID3 skip, plus the saved fuzz crashers in `test/regress/` | clean after patches |
| Byte-flip mutation fuzz, ASan+UBSan | 3000 runs each. Seed 1 ran before the fixes and found 17 crashes, all the patch-0005 `memcpy` bug. Seed 2 (after 0005) and seed 3 (final code) found 0. |
| libFuzzer (ASan+UBSan) | final code: 120 s in `run_tests.sh` (194k runs) and 3 × 120 s with seeds 11/12/13 (~576k runs), all clean |
| Arm (QEMU M33) output vs host | 23/23 bit-exact, both CLZ variants |
| RISC-V (QEMU rv32) output vs host | 5/5 tested vectors bit-exact |

UBSan census, not gating (`out/ubsan_sites.txt`):
* 72 sites shift negative values left (dct32/imdct/…). GCC documents signed `<<` as two's complement.
* 3 sites shift into the sign bit.
* 35 imdct sites overflow signed integers, **only on corrupt input**. Valid vectors produce no overflows. The `-fwrapv` build is bit-identical, so `-fwrapv` is a cheap way to make this defined if you want.

## Bugs found and fixed (commits 1–9 on this branch)
1. **0001: no host platform.** `assembly.h` had no generic path, so x86-64 builds stopped at `#error`. Added a portable C block, bit-exact with the smull and mulh paths.
2. **0002: CLZ loop.** Replaced it with `__builtin_clz` (Arm gcc, RISC-V and generic). It compiles to 5 inline `clz` instructions on the M33, and the signed-overflow UB of `x <<= 1` is gone. Output is identical. It only saves about 350 instructions per frame (~0.1 %), because CLZ has only 5 call sites and runs a few times per granule.
3. **0003: MPEG-2.5 never decoded.** `SYNCWORDL` was `0xf0` (12-bit sync), so 8/11.025/12 kHz files gave 0 frames. Upstream also treated reserved version `01` as MPEG-1 and "decoded" layer 1/2 headers as layer 3, and `MP3GetLastFrameInfo` then reported 0 Hz / 0 samples. Now uses an 11-bit sync and rejects both. `-DHELIX_NO_MPEG25` restores the old sync.
4. **0004: heap over-read and table over-read.** Inputs shorter than header + side info were over-read (ASan). `sfBand->l[region0+region1+2]` could reach index 24 of a 23-entry table (UBSan bounds).
5. **0005: `memcpy` with size −1.** In free-format mode, a header with the pad bit set and the next sync word right after it gives nSlots = −1. Oversized free-format frames could also overflow `mainBuf`. Found by libFuzzer + ASan. nSlots is now bounds-checked, and normal headers reset free mode.
6. **0006: `GetBits` shifts by ≥ 32 after the bit buffer runs out.** This is UB, and x86 and Arm give different results. Found by libFuzzer + UBSan.
7. **0007: 2-byte over-read of the CRC word** at end of buffer (libFuzzer + ASan).
8. **0008: `MP3FindFreeSync` read header byte 2 past the buffer** (libFuzzer + ASan).
9. **0009: intensity stereo read past the `ISFMpeg1[2][7]` table.** 4-bit is_pos values 8–15 indexed past the table (global-buffer-overflow, libFuzzer + ASan). Values ≥ 7 are now treated as "illegal position", and the MPEG-2 index is clamped to 15.

The over-read bugs (4, 7, 8, 9) read a few bytes past a buffer or table. On the Pico they would
not crash, but they read stale or neighbouring memory. Bug 5 is a real memory-corruption bug:
`memcpy` of `(size_t)-1`, or a `mainBuf` overflow, would trash RAM on the Pico. Bug 6 makes
decoding differ between platforms. Bugs 4–9 all need a corrupt or hostile file, while bug 3
breaks valid MPEG-2.5 files.

## Embedded: Cortex-M33 (RP2350 Arm cores)
* **Asm path:** with `-DARM` the `__GNUC__ && ARM` block of `assembly.h` is selected (confirmed with `#warning` probes: GCC-ARM block, `__thumb2__`). The objects are `Tag_CPU_arch v8-M.mainline, THUMB, FPv5-D16`. The disassembly has **169 `smull`** (MULSHIFT32 inline asm), **168 `smlal`** (compiler-generated from MADD64), and **30 `eor.w …, asr #31` / 32 `sub.w …, asr #31`** pairs (FASTABS inline asm, assembles as Thumb-2). It also has 5 `clz` and **no `__aeabi_lmul` or other runtime-helper calls**. `-DARM` must be defined, or the build stops at `#error`.
  Don't use `real/arm/asmpoly_gcc.S`. It is ARM-mode (A32) code, which the M33 cannot execute, and the C `polyphase.c` is what's built.
* **Code size** (decoder library only, `-O2`, `arm-none-eabi-size`): **text 31,320 B, data 640 B, bss 0**.
  `hufftabs` is 8,964 B, and `imdct` 4,220 B. The 640 B of data is non-`const` tables (`pow43`, `pow43_14`, `fastWin36`, …). On the Pico, keeping them in RAM is fine; making them `const` would move them to flash.
* **Decoder RAM:** **23,816 B** in 8 `malloc` calls from `MP3InitDecoder`. Sizes measured on the target with `sizeof`: SubbandInfo 8,708, IMDCTInfo 6,944, HuffmanInfo 4,624, MP3DecInfo 2,032 (contains the 1,940 B bit reservoir), DequantInfo 840, SideInfo 328, ScaleFactorInfo 284, FrameHeader 56. The allocator adds a few bytes per block on top.
  **Stack:** 412 B high-water for the decode loop, measured by stack painting on the M33 build. That includes the harness's `fwrite`. `-fstack-usage`: the largest frame is `xmp3_IMDCT` at 304 B.
  **A player also needs:** PCM output of 4,608 B per stereo frame (×2 for double buffering) and an input buffer of at least 1,940 B (4–8 KB recommended). That's about 35–40 KB total out of the RP2350's 520 KB.
* **Speed (QEMU instruction counts, not cycles).** I ran with `-icount shift=0`, where 1 guest instruction is 1 ns of virtual time, and timed each `MP3Decode()` call with SysTick. SysTick ticks once per 50 instructions, calibrated with a 20,000,000-instruction loop: 400,000 ticks. Results:
  * 44.1 kHz stereo: **350–381 k instructions/frame on average** (128–320 kbps, CBR and VBR). The worst single frame was **429 k** (192 kbps stereo). A frame of pure silence or the Info frame costs ~221 k, which is the fixed synthesis cost.
  * 44.1 kHz mono: 182 k. MPEG-2 22/24 kHz stereo: 154–187 k. MPEG-2.5 8–11 kHz: 92–196 k.
  * QEMU does not model the pipeline, flash/XIP wait states or the cache. **Cycles = instructions × CPI.** CPI was not measured here.
  * Budget: a 44.1 kHz frame lasts 26.1 ms, which is 3.92 M cycles at 150 MHz. If CPI were 1.0–2.0 (an *assumption*, not a measurement), 381 k instructions/frame would take 10–20 % of one core, and the 429 k worst-case frame 11–22 %. To get real cycles, run the same `decode.elf` logic on a Pico 2 and read the DWT `CYCCNT` or SysTick around `MP3Decode`. Put hot code in SRAM (`__not_in_flash_func` / copy-to-RAM) to avoid XIP misses.

## Embedded: RISC-V (Hazard3)
The `__riscv` block (`mulh` for MULSHIFT32, `mulh`+`mul` for MADD64) builds and runs under QEMU and is
**bit-exact with the host**. Code size: text 36,262 B, data 640 B. Instruction counts from `minstret` under
`-icount`: **615–634 k/frame on average, 674 k worst**, for 44.1 kHz stereo, and 319 k for MPEG-2.5 11 kHz stereo.
That is about 1.7× the Arm count: RV32 has no `smlal`, so each 64-bit multiply-accumulate takes several instructions.
For the Pico 2, use the Arm cores for MP3.

## Limitations / not covered
* No intensity-stereo, free-format or CRC-protected *valid* vectors. LAME doesn't produce them, and the ISO 11172-4 compliance streams weren't available offline. Those paths were only exercised by fuzzing, so accuracy there is unverified.
* Speed numbers are QEMU instruction counts. No hardware cycle measurements were made.
* The reference is a single decoder (ffmpeg mp3float). Its agreement with Helix at the 16-bit rounding floor is strong evidence, but it is not an ISO compliance test.
* License: RPSL/RCSL (RealNetworks). Fine for DIY; read it before shipping a product.
