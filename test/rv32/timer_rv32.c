/* RISC-V (M-mode, qemu virt, picolibc semihost) support for test/decode.c -DHELIX_TIMING:
 * helix_timer_read() returns retired instructions (minstret/minstreth). Under QEMU this
 * counter is only exact with -icount; it is a pure instruction count, not cycles. */
#include <stdint.h>
unsigned long long helix_timer_read(void)
{
	uint32_t hi, lo, hi2;
	do {
		__asm__ volatile("csrr %0, minstreth" : "=r"(hi));
		__asm__ volatile("csrr %0, minstret" : "=r"(lo));
		__asm__ volatile("csrr %0, minstreth" : "=r"(hi2));
	} while (hi != hi2);
	return ((unsigned long long)hi << 32) | lo;
}
#define PAINT_BYTES (16 * 1024)
#define PAINT_WORD 0xA5C3E1F0u
static uint32_t *paint_top;
__attribute__((noinline)) void helix_stack_paint(void)
{
	uint32_t *sp; __asm__ volatile("mv %0, sp" : "=r"(sp));
	paint_top = sp;	/* leaf, no stack frame */
	for (uint32_t *p = paint_top - PAINT_BYTES / 4; p < paint_top; p++) *p = PAINT_WORD;
}
unsigned long helix_stack_used(void)
{
	uint32_t *p = paint_top - PAINT_BYTES / 4;
	while (p < paint_top && *p == PAINT_WORD) p++;
	return (unsigned long)((char *)paint_top - (char *)p);
}
