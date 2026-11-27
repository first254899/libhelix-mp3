#!/usr/bin/env bash
# Repeatable test run for the Helix MP3 decoder (host + Cortex-M33 + RISC-V).
#   ./run_tests.sh                 full run (~6 min)
#   FUZZ_SECS=30 FLIP_ITERS=500 ./run_tests.sh   quicker
# Needs: gcc clang ffmpeg lame python3-numpy gcc-arm-none-eabi libnewlib-arm-none-eabi
#        qemu-system-arm qemu-system-misc gcc-riscv64-unknown-elf picolibc-riscv64-unknown-elf
set -uo pipefail
cd "$(dirname "$0")"
FUZZ_SECS=${FUZZ_SECS:-120}; FLIP_ITERS=${FLIP_ITERS:-3000}
FAIL=0; S=out/summary.txt; mkdir -p out/host out/arm out/rv32 out/ab out/fuzz-artifacts; : > $S
say() { echo "$*" | tee -a $S; }
check() { if [ "$2" = 0 ]; then say "PASS  $1"; else say "FAIL  $1"; FAIL=1; fi; }

make -s all >out/build.log 2>&1; check "build host/asan/ubsan/fuzz/arm/rv32 (see out/build.log)" $?
grep -iq "warning" out/build.log && say "      (compiler warnings present, see out/build.log)"
[ -f vectors/m1_44k_128_js_sine.mp3 ] || ./test/gen_vectors.sh >/dev/null

say "== 1. accuracy vs ffmpeg mp3float =="
python3 test/run_suite.py build/host/decode > out/suite.txt 2>&1; rc=$?; cat out/suite.txt >> $S; check "accuracy suite" $rc

say "== 2. bit-exactness of variants (host) =="
n=0; d1=0; d2=0
for f in vectors/*.mp3; do b=$(basename $f .mp3); n=$((n+1))
  ./build/host/decode -q --raw $f out/host/$b.pcm >/dev/null
  ./build/host-legacyclz/decode -q --raw $f out/ab/$b.legacyclz >/dev/null
  ./build/host-fwrapv/decode -q --raw $f out/ab/$b.fwrapv >/dev/null
  cmp -s out/host/$b.pcm out/ab/$b.legacyclz || d1=$((d1+1))
  cmp -s out/host/$b.pcm out/ab/$b.fwrapv || d2=$((d2+1))
done
check "CLZ patch: __builtin_clz vs original loop, $n vectors, $d1 differ" $d1
check "-fwrapv build identical, $n vectors, $d2 differ" $d2
# upstream (only the portable-C patch) vs fully patched, on vectors upstream can decode (MPEG1/2)
rm -rf build/baseline && git worktree prune && git worktree add -q -f build/baseline $(git log --format=%H --grep="portable C fallback" -1) 2>/dev/null
d3=0; m=0
if gcc -O2 -w -Ibuild/baseline/pub -Ibuild/baseline/real build/baseline/mp3dec.c build/baseline/mp3tabs.c build/baseline/real/*.c test/decode.c -o build/baseline/decode; then
  for f in vectors/m1_*.mp3 vectors/m2_*.mp3; do b=$(basename $f .mp3); m=$((m+1))
    ./build/baseline/decode -q --raw $f out/ab/$b.upstream >/dev/null
    cmp -s out/host/$b.pcm out/ab/$b.upstream || d3=$((d3+1)); done
else d3=99; fi
check "robustness patches don't change valid MPEG1/2 output vs upstream ($m vectors, $d3 differ)" $d3

say "== 3. sanitizers =="
bad=0
for f in vectors/*.mp3 test/regress/* ; do [ -f "$f" ] || continue
  for o in "" --no-id3; do
    ./build/host-asan/decode -q $o "$f" /tmp/helix_o.wav >/dev/null 2>/tmp/helix_san.log || { bad=$((bad+1)); say "  ASan/UBSan: $f $o: $(grep -m1 -E 'ERROR|runtime error' /tmp/helix_san.log)"; }
  done; done
check "ASan+UBSan (memory, bounds, shift-exponent...) on all vectors + saved fuzz crashers" $bad
for f in vectors/*.mp3 test/regress/*; do [ -f "$f" ] && ./build/host-ubsan-census/decode -q --no-id3 $f /tmp/helix_o.wav 2>&1 >/dev/null; done \
  | grep "runtime error" | sed -E 's/:([0-9]+):[0-9]+: runtime error: /:\1|/' \
  | awk -F'|' '{m=$2; gsub(/-?[0-9]+/,"N",m); print $1"|"m}' | sort -u > out/ubsan_sites.txt
say "  info: UBSan census (arithmetic UB, excluded from gating; GCC defines signed << as two's complement,"
say "        overflow only seen on corrupt input and wraps; -fwrapv build is bit-identical). Distinct sites:"
awk -F'|' '{print $2}' out/ubsan_sites.txt | sort | uniq -c | sort -rn | sed 's/^/        /' | tee -a $S >/dev/null
say "== 4. fuzzing =="
python3 test/flipfuzz.py build/host-asan/decode $FLIP_ITERS 3 > out/flipfuzz.log 2>&1; rc=$?
say "  $(tail -1 out/flipfuzz.log)"; check "byte-flip mutation fuzz ($FLIP_ITERS runs, ASan+UBSan)" $rc
if [ -x build/fuzz/fuzz_mp3 ]; then
  mkdir -p out/corpus; for f in vectors/m*.mp3; do head -c 6000 $f > out/corpus/$(basename $f); done
  ./build/fuzz/fuzz_mp3 -max_total_time=$FUZZ_SECS -max_len=16384 -artifact_prefix=out/fuzz-artifacts/ -print_final_stats=1 out/corpus > out/libfuzzer.log 2>&1; rc=$?
  say "  $(grep -E '^Done|number_of_executed_units' out/libfuzzer.log | tr '\n' ' ')"
  check "libFuzzer ${FUZZ_SECS}s (ASan+UBSan)" $rc
fi

say "== 5. Cortex-M33 (qemu-system-arm mps2-an505, -icount shift=0) =="
cal=$(timeout 60 qemu-system-arm -M mps2-an505 -nographic -monitor none -serial none -icount shift=0 \
      -semihosting-config enable=on,target=native,arg=decode,arg=--calibrate -kernel build/arm/decode.elf)
say "  $cal"
IPT=$(echo "$cal" | awk -F'[= ]' '{print $3/$5}')   # instructions per SysTick tick
say "  SysTick calibration: $IPT instructions/tick"
ad=0; printf '  %-24s %-9s %10s %10s %10s %12s\n' vector arm=host instr/frm min max legacyCLZ | tee -a $S
for f in vectors/*.mp3; do b=$(basename $f .mp3)
  r=$(./test/run_qemu_arm.sh build/arm/decode.elf $f out/arm/$b.pcm)
  rl=$(./test/run_qemu_arm.sh build/arm-legacyclz/decode.elf $f out/arm/$b.legacy.pcm)
  cmp -s out/host/$b.pcm out/arm/$b.pcm && be=yes || { be=NO; ad=$((ad+1)); }
  cmp -s out/host/$b.pcm out/arm/$b.legacy.pcm || { be="$be/legacyNO"; ad=$((ad+1)); }
  t=$(echo "$r" | sed -nE 's/.*per_frame_avg=([0-9]+) min=([0-9]+) max=([0-9]+).*/\1 \2 \3/p')
  tl=$(echo "$rl" | sed -nE 's/.*per_frame_avg=([0-9]+).*/\1/p')
  [ -n "$t" ] && printf '  %-24s %-9s %10.0f %10.0f %10.0f %12.0f\n' $b $be $(echo $t | awk -v k=$IPT '{print $1*k, $2*k, $3*k}') $(awk -v k=$IPT -v x=${tl:-0} 'BEGIN{print x*k}') | tee -a $S \
              || printf '  %-24s %-9s (no frames)\n' $b $be | tee -a $S
done
check "Arm build output bit-exact with host (both CLZ variants)" $ad
say "  $(./test/run_qemu_arm.sh build/arm/decode.elf vectors/m1_44k_128_js_sine.mp3 /tmp/helix_o.pcm | grep -E 'SIZES|STACK' | tr '\n' ' ')"

say "== 6. RISC-V rv32imac+Zba/Zbb/Zbs (qemu-system-riscv32 virt, -icount shift=0, minstret) =="
rd=0
for f in vectors/m1_44k_128_js_sine.mp3 vectors/m1_44k_320_js_sweep.mp3 vectors/m1_44k_vbr_noise.mp3 vectors/m25_11k_32_st_lr.mp3 vectors/bad_bitflip.mp3; do b=$(basename $f .mp3)
  r=$(timeout 600 qemu-system-riscv32 -M virt -bios none -nographic -monitor none -serial none -icount shift=0 \
      -semihosting-config enable=on,target=native,arg=decode,arg=-q,arg=--raw,arg=$f,arg=out/rv32/$b.pcm -kernel build/rv32/decode.elf 2>&1)
  cmp -s out/host/$b.pcm out/rv32/$b.pcm && be=yes || { be=NO; rd=$((rd+1)); }
  say "  $b rv32=host:$be instr/frame $(echo "$r" | sed -nE 's/.*per_frame_avg=([0-9]+) min=([0-9]+) max=([0-9]+).*/avg=\1 min=\2 max=\3/p')"
done
check "RISC-V build output bit-exact with host" $rd

say "== 7. code size (decoder library only, no harness/libc) =="
say "  Cortex-M33 -O2: $(arm-none-eabi-size -t build/arm/libhelix.a | tail -1 | awk '{print "text="$1" data="$2" bss="$3}')"
say "  RV32 -O2:       $(riscv64-unknown-elf-size -t build/rv32/libhelix.a | tail -1 | awk '{print "text="$1" data="$2" bss="$3}')"

say "== OVERALL: $([ $FAIL = 0 ] && echo PASS || echo FAIL) =="
exit $FAIL
