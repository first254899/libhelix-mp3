#!/usr/bin/env bash
# Run the Cortex-M33 build under qemu-system-arm (mps2-an505) with -icount shift=0
# (1 guest instruction = 1 ns virtual time) and semihosting file I/O.
# usage: run_qemu_arm.sh <elf> <in.mp3> <out.pcm>
exec timeout 600 qemu-system-arm -M mps2-an505 -nographic -monitor none -serial none -icount shift=0 \
  -semihosting-config enable=on,target=native,arg=decode,arg=-q,arg=--raw,arg="$2",arg="$3" -kernel "$1"
