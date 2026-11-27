# Helix MP3 decoder test build. Outputs go to build/ (rebuildable).
SRCS  := mp3dec.c mp3tabs.c $(wildcard real/*.c)
INC   := -Ipub -Ireal
HARN  := test/decode.c
B     := build
WARN  := -Wall -Wno-unused-variable -Wno-unused-but-set-variable

# ---------- host ----------
HOSTCC ?= gcc
$(B)/host/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) -O2 $(WARN) $(INC) $(SRCS) $(HARN) -o $@

# original CLZ loop (for A/B check of the CLZ patch)
$(B)/host-legacyclz/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) -O2 $(WARN) -DHELIX_LEGACY_CLZ $(INC) $(SRCS) $(HARN) -o $@

# gating sanitizer build: ASan + UBSan, abort on first error. 'shift-base' (left shift of
# negative / into sign bit) and 'signed-integer-overflow' (fixed-point wrap on corrupt data)
# are arithmetic, not memory, UB; they are counted by the host-ubsan-census build instead.
# GCC documents signed '<<' as two's-complement; overflow wraps in practice (use -fwrapv to
# make it defined - output verified bit-identical, see host-fwrapv).
SAN := -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize=shift-base,signed-integer-overflow -fno-sanitize-recover=all
SANALL := -O1 -g -fno-omit-frame-pointer -fsanitize=undefined
$(B)/host-asan/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) $(SAN) $(WARN) $(INC) $(SRCS) $(HARN) -o $@

$(B)/host-asan-legacyclz/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) $(SAN) -DHELIX_LEGACY_CLZ $(WARN) $(INC) $(SRCS) $(HARN) -o $@

$(B)/host-fwrapv/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) -O2 -fwrapv $(WARN) $(INC) $(SRCS) $(HARN) -o $@
$(B)/host-ubsan-census/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) $(SANALL) $(WARN) $(INC) $(SRCS) $(HARN) -o $@
$(B)/host-ubsan-census-legacyclz/decode: $(SRCS) $(HARN) real/assembly.h
	@mkdir -p $(@D)
	$(HOSTCC) $(SANALL) -DHELIX_LEGACY_CLZ $(WARN) $(INC) $(SRCS) $(HARN) -o $@

# libFuzzer target (clang)
$(B)/fuzz/fuzz_mp3: $(SRCS) test/fuzz_mp3.c real/assembly.h
	@mkdir -p $(@D)
	clang -O1 -g -fsanitize=fuzzer,address,undefined -fno-sanitize=shift-base,signed-integer-overflow -fno-sanitize-recover=all $(INC) $(SRCS) test/fuzz_mp3.c -o $@

# ---------- Cortex-M33 (RP2350 Arm cores) ----------
ARMCC    := arm-none-eabi-gcc
ARMFLAGS := -mcpu=cortex-m33 -mthumb -mfloat-abi=hard -mfpu=fpv5-sp-d16 -O2 -DARM -ffunction-sections -fdata-sections
# decoder library only (what you would link into a Pico 2 firmware)
$(B)/arm/libhelix.a: $(SRCS) real/assembly.h
	@mkdir -p $(B)/arm/obj
	cd $(B)/arm/obj && for f in $(SRCS); do $(ARMCC) $(ARMFLAGS) $(addprefix -I$(CURDIR)/,pub real) -c $(CURDIR)/$$f -o $$(basename $$f .c).o || exit 1; done
	arm-none-eabi-ar rcs $@ $(B)/arm/obj/*.o
# full test program for qemu-system-arm -M mps2-an505 (semihosting)
$(B)/arm/decode.elf: $(B)/arm/libhelix.a $(HARN) test/arm/startup_m33.c test/arm/an505.ld
	$(ARMCC) $(ARMFLAGS) -DHELIX_TIMING -DHELIX_SIZES $(INC) $(HARN) test/arm/startup_m33.c $(B)/arm/libhelix.a \
	  -nostartfiles --specs=rdimon.specs -T test/arm/an505.ld -Wl,--gc-sections -Wl,-Map=$(B)/arm/decode.map -o $@

# same, with the original CLZ loop (A/B for the CLZ patch on target)
$(B)/arm-legacyclz/libhelix.a: $(SRCS) real/assembly.h
	@mkdir -p $(B)/arm-legacyclz/obj
	cd $(B)/arm-legacyclz/obj && for f in $(SRCS); do $(ARMCC) $(ARMFLAGS) -DHELIX_LEGACY_CLZ $(addprefix -I$(CURDIR)/,pub real) -c $(CURDIR)/$$f -o $$(basename $$f .c).o || exit 1; done
	arm-none-eabi-ar rcs $@ $(B)/arm-legacyclz/obj/*.o
$(B)/arm-legacyclz/decode.elf: $(B)/arm-legacyclz/libhelix.a $(HARN) test/arm/startup_m33.c test/arm/an505.ld
	$(ARMCC) $(ARMFLAGS) -DHELIX_TIMING $(INC) $(HARN) test/arm/startup_m33.c $(B)/arm-legacyclz/libhelix.a \
	  -nostartfiles --specs=rdimon.specs -T test/arm/an505.ld -Wl,--gc-sections -o $@

# ---------- RISC-V (RP2350 Hazard3 cores: rv32imac + Zba/Zbb/Zbs) ----------
RVCC    := riscv64-unknown-elf-gcc
RVARCH  ?= rv32imac_zicsr_zifencei_zba_zbb_zbs
RVFLAGS := --specs=picolibc.specs -march=$(RVARCH) -mabi=ilp32 -O2 -ffunction-sections -fdata-sections
$(B)/rv32/libhelix.a: $(SRCS) real/assembly.h
	@mkdir -p $(B)/rv32/obj
	cd $(B)/rv32/obj && for f in $(SRCS); do $(RVCC) $(RVFLAGS) $(addprefix -I$(CURDIR)/,pub real) -c $(CURDIR)/$$f -o $$(basename $$f .c).o || exit 1; done
	riscv64-unknown-elf-ar rcs $@ $(B)/rv32/obj/*.o
$(B)/rv32/decode.elf: $(B)/rv32/libhelix.a $(HARN) test/rv32/timer_rv32.c
	$(RVCC) $(RVFLAGS) --oslib=semihost --crt0=semihost -DHELIX_TIMING -DHELIX_SIZES $(INC) $(HARN) test/rv32/timer_rv32.c $(B)/rv32/libhelix.a \
	  -Wl,--defsym=__flash=0x80000000 -Wl,--defsym=__flash_size=0x00200000 \
	  -Wl,--defsym=__ram=0x80200000 -Wl,--defsym=__ram_size=0x00e00000 -Wl,--defsym=__stack_size=0x10000 \
	  -T picolibc.ld -Wl,--gc-sections -o $@

host: $(B)/host/decode $(B)/host-legacyclz/decode $(B)/host-asan/decode $(B)/host-asan-legacyclz/decode $(B)/host-ubsan-census/decode $(B)/host-ubsan-census-legacyclz/decode $(B)/host-fwrapv/decode
arm: $(B)/arm/libhelix.a $(B)/arm/decode.elf $(B)/arm-legacyclz/decode.elf
# baseline rv32imac without bit-manip (CLZ then becomes a libgcc call) - compile check only
$(B)/rv32-imac/libhelix.a: $(SRCS) real/assembly.h
	@mkdir -p $(B)/rv32-imac/obj
	cd $(B)/rv32-imac/obj && for f in $(SRCS); do $(RVCC) --specs=picolibc.specs -march=rv32imac_zicsr -mabi=ilp32 -O2 $(addprefix -I$(CURDIR)/,pub real) -c $(CURDIR)/$$f -o $$(basename $$f .c).o || exit 1; done
	riscv64-unknown-elf-ar rcs $@ $(B)/rv32-imac/obj/*.o
rv32: $(B)/rv32/libhelix.a $(B)/rv32/decode.elf $(B)/rv32-imac/libhelix.a
fuzz: $(B)/fuzz/fuzz_mp3
all: host arm rv32 fuzz
clean:
	rm -rf $(B)
.PHONY: host arm rv32 fuzz all clean
