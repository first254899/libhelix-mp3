#!/usr/bin/env bash
# Generate MP3 test vectors with ffmpeg (signal) + lame (encoder). Output: vectors/
set -euo pipefail
cd "$(dirname "$0")/.."
V=vectors; mkdir -p $V/src; T=$V/src
D=5   # seconds
ff() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
# --- source signals (s16 WAV) ---
src() { # name rate channels expr
  ff -f lavfi -i "aevalsrc='$4':s=$2:d=$D" -ac $3 -c:a pcm_s16le $T/$1.wav; }
for r in 8000 11025 22050 24000 44100 48000; do
  src sine1k_$r $r 2 "0.5*sin(2*PI*1000*t)|0.5*sin(2*PI*1000*t)"
  src sine1k_mono_$r $r 1 "0.5*sin(2*PI*1000*t)"
done
src lr_44100 44100 2 "0.5*sin(2*PI*440*t)|0.5*sin(2*PI*1000*t)"
src lr_11025 11025 2 "0.5*sin(2*PI*300*t)|0.5*sin(2*PI*700*t)"
# log sweep 20 Hz -> 20 kHz (or Nyquist*0.9)
sweep() { local f2=$2; src sweep_$1 $1 2 "0.5*sin(2*PI*20*$D/log($f2/20)*(exp(t/$D*log($f2/20))-1))|0.5*sin(2*PI*20*$D/log($f2/20)*(exp(t/$D*log($f2/20))-1))"; }
sweep 44100 20000; sweep 24000 10800
ff -f lavfi -i "anoisesrc=color=white:amplitude=0.3:seed=1:r=44100:d=$D" -ac 2 -c:a pcm_s16le $T/noise_44100.wav
ff -f lavfi -i "anullsrc=r=44100:cl=stereo" -t $D -c:a pcm_s16le $T/silence_44100.wav
# transients (click train + tone) -> forces short blocks / window switching
src trans_44100 44100 2 "0.3*sin(2*PI*700*t)+0.6*exp(-200*mod(t,0.25))*sin(2*PI*3000*t)|0.3*sin(2*PI*500*t)+0.6*exp(-200*mod(t+0.1,0.25))*sin(2*PI*2500*t)"

L="lame --quiet --noreplaygain"
# --- MPEG1 ---
$L -b 128 -m j $T/sine1k_44100.wav  $V/m1_44k_128_js_sine.mp3
$L -b 192 -m s $T/sine1k_48000.wav  $V/m1_48k_192_st_sine.mp3
$L -b 320 -m j $T/sweep_44100.wav   $V/m1_44k_320_js_sweep.mp3
$L -V 2        $T/noise_44100.wav   $V/m1_44k_vbr_noise.mp3
$L -V 0        $T/trans_44100.wav   $V/m1_44k_vbr_trans.mp3
$L -b 192 -m s $T/lr_44100.wav      $V/m1_44k_192_st_lr.mp3
$L -b 128 -m j $T/lr_44100.wav      $V/m1_44k_128_js_lr.mp3
$L -b 128 -m d $T/lr_44100.wav      $V/m1_44k_128_dual_lr.mp3
$L -b 128 -m m $T/sine1k_mono_44100.wav $V/m1_44k_128_mono_sine.mp3
$L -b 128      $T/silence_44100.wav $V/m1_44k_128_silence.mp3
$L -b 256 -m s $T/noise_44100.wav   $V/m1_44k_256_st_noise.mp3
# --- MPEG2 (LSF) ---
$L -b 64 -m j --resample 22.05 $T/sine1k_22050.wav  $V/m2_22k_64_js_sine.mp3
$L -V 4        $T/sweep_24000.wav   $V/m2_24k_vbr_sweep.mp3
$L -b 32 -m m --resample 24 $T/sine1k_mono_24000.wav $V/m2_24k_32_mono_sine.mp3
# --- MPEG2.5 ---
$L -b 16 -m m --resample 8 $T/sine1k_mono_8000.wav  $V/m25_8k_16_mono_sine.mp3
$L -b 32 -m s --resample 11.025 $T/lr_11025.wav      $V/m25_11k_32_st_lr.mp3
$L -b 24 -m j --resample 11.025 $T/sine1k_11025.wav  $V/m25_11k_24_js_sine.mp3
# --- ID3v2 tag at start (with a 64 KiB cover picture full of 0xFF bytes = fake sync words) ---
python3 - <<'PY'
import random; random.seed(7)
b=bytearray(b'\x89PNG\r\n\x1a\n')+bytes(random.choice([0xff,0xfb,0xe3,0x00,random.randrange(256)]) for _ in range(65536))
open('vectors/src/fake_cover.png','wb').write(b)
PY
$L -b 128 --tt "Helix test" --ta "Tester" --add-id3v2 --ti $T/fake_cover.png $T/sine1k_44100.wav $V/m1_44k_128_id3v2_sine.mp3 2>/dev/null || \
  $L -b 128 --tt "Helix test" --ta "Tester" --add-id3v2 $T/sine1k_44100.wav $V/m1_44k_128_id3v2_sine.mp3
# --- damaged files (deterministic) ---
python3 - <<'PY'
import random
d=open('vectors/m1_44k_128_js_sine.mp3','rb').read()
open('vectors/bad_truncated.mp3','wb').write(d[:int(len(d)*0.6)+137])   # cut mid-frame
r=random.Random(1234); b=bytearray(d)
for _ in range(len(b)//100): b[r.randrange(len(b))]^=1<<r.randrange(8)  # ~1% bytes bit-flipped
open('vectors/bad_bitflip.mp3','wb').write(bytes(b))
r=random.Random(99); b=bytearray(open('vectors/m1_44k_vbr_noise.mp3','rb').read())
for _ in range(40):                                                      # 40 random 64-byte garbage bursts
    p=r.randrange(len(b)-64); b[p:p+64]=bytes(r.randrange(256) for _ in range(64))
open('vectors/bad_garbage.mp3','wb').write(bytes(b))
open('vectors/bad_empty.mp3','wb').write(b'')
open('vectors/bad_header_only.mp3','wb').write(d[:4])
PY
ls -la $V/*.mp3 | wc -l
