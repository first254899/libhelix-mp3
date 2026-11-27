/* Minimal Cortex-M33 startup for QEMU mps2-an505 + ARM semihosting (newlib rdimon).
 * Provides: vector table, FPU enable, .bss clear, argv from SYS_GET_CMDLINE,
 * SysTick-based helix_timer_read() and a calibration loop for QEMU -icount. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern uint32_t _estack, __bss_start__, __bss_end__;
extern int main(int, char **);
extern void initialise_monitor_handles(void);
void Reset_Handler(void);

static void Fault_Handler(void)
{
	printf("FAULT: CFSR=%08lx HFSR=%08lx\n", *(volatile uint32_t *)0xE000ED28, *(volatile uint32_t *)0xE000ED2C);
	exit(3);
}

static volatile uint32_t systick_ovf;
static void SysTick_Handler(void) { systick_ovf++; }

__attribute__((section(".vectors"), used))
void (*const vectors[16])(void) = {
	(void (*)(void))&_estack, Reset_Handler, Fault_Handler, Fault_Handler, Fault_Handler,
	Fault_Handler, Fault_Handler, Fault_Handler, 0, 0, 0, Fault_Handler, Fault_Handler, 0,
	Fault_Handler, SysTick_Handler,
};

#define SYST_CSR (*(volatile uint32_t *)0xE000E010)
#define SYST_RVR (*(volatile uint32_t *)0xE000E014)
#define SYST_CVR (*(volatile uint32_t *)0xE000E018)

unsigned long long helix_timer_read(void)
{
	uint32_t o1, v, o2;
	do { o1 = systick_ovf; v = SYST_CVR; o2 = systick_ovf; } while (o1 != o2);
	/* if the counter wrapped between reads and the IRQ is pending, account for it */
	return ((unsigned long long)o1 << 24) + (0xFFFFFFu - v);
}

static int semihost(int op, void *arg)
{
	register int r0 __asm__("r0") = op;
	register void *r1 __asm__("r1") = arg;
	__asm__ volatile("bkpt 0xAB" : "+r"(r0) : "r"(r1) : "memory");
	return r0;
}

/* 2 instructions per iteration (subs + bne) */
__attribute__((noinline)) static void spin(uint32_t n)
{
	__asm__ volatile("1: subs %0, %0, #1\n\tbne 1b" : "+r"(n) :: "cc");
}

static char cmdline[512];
static char *argv_[16];

void Reset_Handler(void)
{
	/* enable CP10/CP11 (FPU) */
	*(volatile uint32_t *)0xE000ED88 |= (0xFu << 20);
	__asm__ volatile("dsb\n\tisb");
	for (uint32_t *p = &__bss_start__; p < &__bss_end__; p++) *p = 0;
	initialise_monitor_handles();

	SYST_RVR = 0xFFFFFF; SYST_CVR = 0; SYST_CSR = 7;	/* core clock, IRQ, enable */

	struct { char *buf; int len; } blk = { cmdline, sizeof(cmdline) };
	int argc = 0;
	if (semihost(0x15 /* SYS_GET_CMDLINE */, &blk) == 0) {
		char *s = cmdline;
		while (*s && argc < 15) {
			while (*s == ' ') *s++ = 0;
			if (!*s) break;
			argv_[argc++] = s;
			while (*s && *s != ' ') s++;
		}
	}
	argv_[argc] = 0;
	if (argc >= 2 && !strcmp(argv_[1], "--calibrate")) {
		const uint32_t n = 10000000;
		unsigned long long t0 = helix_timer_read();
		spin(n);
		unsigned long long dt = helix_timer_read() - t0;
		printf("CALIB instructions=%lu ticks=%llu\n", (unsigned long)(2 * n), dt);
		exit(0);
	}
	exit(main(argc, argv_));
}

/* -nostartfiles drops crti/crtn: provide empty hooks used by newlib's init/fini arrays */
void _init(void) {}
void _fini(void) {}

/* stack high-water mark: paint the unused stack below the current SP, then scan.
 * Measures stack used by MP3FindSyncWord/MP3Decode/fwrite inside the decode loop
 * relative to the caller's frame. */
#define PAINT_BYTES (32 * 1024)
#define PAINT_WORD 0xA5C3E1F0u
static uint32_t *paint_top;
__attribute__((noinline)) void helix_stack_paint(void)
{
	uint32_t *sp; __asm__ volatile("mov %0, sp" : "=r"(sp));
	paint_top = sp;	/* leaf function with no stack frame (checked in disassembly), so SP == caller SP */
	for (uint32_t *p = paint_top - PAINT_BYTES / 4; p < paint_top; p++) *p = PAINT_WORD;
}
unsigned long helix_stack_used(void)
{
	uint32_t *p = paint_top - PAINT_BYTES / 4;
	while (p < paint_top && *p == PAINT_WORD) p++;
	return (unsigned long)((char *)paint_top - (char *)p);
}
