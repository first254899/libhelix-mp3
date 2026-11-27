/* decode.c - minimal CLI harness for the Helix fixed-point MP3 decoder.
 *
 *   decode [options] in.mp3 out.{wav|pcm}
 *     --raw        write raw interleaved s16le instead of WAV
 *     --no-id3     do NOT skip an ID3v2 tag at file start (tests resync robustness)
 *     -q           quiet (only the summary line)
 *
 * Whole file is read into a malloc() buffer of EXACTLY the file size so that
 * AddressSanitizer catches any read past the end of the input.
 * Also builds for bare-metal Cortex-M33 (newlib + semihosting) and RISC-V.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "mp3dec.h"

#ifdef HELIX_TIMING
/* provided by the platform startup code */
extern unsigned long long helix_timer_read(void);
extern void helix_stack_paint(void);
extern unsigned long helix_stack_used(void);
#endif
#ifdef HELIX_SIZES
#include "coder.h"	/* internal structs, to report decoder RAM */
#endif

static void put_le32(unsigned char *p, unsigned v) { p[0]=v; p[1]=v>>8; p[2]=v>>16; p[3]=v>>24; }
static void put_le16(unsigned char *p, unsigned v) { p[0]=v; p[1]=v>>8; }

static void write_wav_header(FILE *f, int sr, int nch, unsigned dataBytes)
{
	unsigned char h[44];
	memcpy(h, "RIFF", 4); put_le32(h+4, 36 + dataBytes);
	memcpy(h+8, "WAVEfmt ", 8); put_le32(h+16, 16); put_le16(h+20, 1);
	put_le16(h+22, nch); put_le32(h+24, sr); put_le32(h+28, sr*nch*2);
	put_le16(h+32, nch*2); put_le16(h+34, 16);
	memcpy(h+36, "data", 4); put_le32(h+40, dataBytes);
	fwrite(h, 1, 44, f);
}

/* returns size of ID3v2 tag (incl. header/footer) or 0 */
static long id3v2_size(const unsigned char *b, long n)
{
	if (n < 10 || memcmp(b, "ID3", 3) != 0) return 0;
	if ((b[6] | b[7] | b[8] | b[9]) & 0x80) return 0;
	long sz = ((long)b[6] << 21) | ((long)b[7] << 14) | ((long)b[8] << 7) | b[9];
	sz += 10;
	if (b[5] & 0x10) sz += 10;	/* footer present */
	return sz > n ? n : sz;
}

int main(int argc, char **argv)
{
	int raw = 0, skipId3 = 1, quiet = 0;
	const char *inName = 0, *outName = 0;
	int i;
	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--raw")) raw = 1;
		else if (!strcmp(argv[i], "--no-id3")) skipId3 = 0;
		else if (!strcmp(argv[i], "-q")) quiet = 1;
		else if (!inName) inName = argv[i];
		else outName = argv[i];
	}
	if (!inName || !outName) {
		fprintf(stderr, "usage: %s [--raw] [--no-id3] [-q] in.mp3 out.wav\n", argv[0]);
		return 2;
	}

	FILE *fi = fopen(inName, "rb");
	if (!fi) { fprintf(stderr, "cannot open %s\n", inName); return 2; }
	fseek(fi, 0, SEEK_END);
	long fileSize = ftell(fi);
	fseek(fi, 0, SEEK_SET);
	unsigned char *file = (unsigned char *)malloc(fileSize > 0 ? fileSize : 1);
	if (!file || (fileSize > 0 && fread(file, 1, fileSize, fi) != (size_t)fileSize)) {
		fprintf(stderr, "read error\n"); return 2;
	}
	fclose(fi);

	FILE *fo = fopen(outName, "wb");
	if (!fo) { fprintf(stderr, "cannot open %s\n", outName); return 2; }
	if (!raw) write_wav_header(fo, 44100, 2, 0);	/* placeholder, rewritten at end */

	HMP3Decoder dec = MP3InitDecoder();
	if (!dec) { fprintf(stderr, "MP3InitDecoder failed\n"); return 2; }
#ifdef HELIX_SIZES
	printf("SIZES MP3DecInfo=%u FrameHeader=%u SideInfo=%u ScaleFactorInfo=%u HuffmanInfo=%u "
	       "DequantInfo=%u IMDCTInfo=%u SubbandInfo=%u total_malloc=%u\n",
	       (unsigned)sizeof(MP3DecInfo), (unsigned)sizeof(FrameHeader), (unsigned)sizeof(SideInfo),
	       (unsigned)sizeof(ScaleFactorInfo), (unsigned)sizeof(HuffmanInfo), (unsigned)sizeof(DequantInfo),
	       (unsigned)sizeof(IMDCTInfo), (unsigned)sizeof(SubbandInfo),
	       (unsigned)(sizeof(MP3DecInfo) + sizeof(FrameHeader) + sizeof(SideInfo) + sizeof(ScaleFactorInfo) +
			  sizeof(HuffmanInfo) + sizeof(DequantInfo) + sizeof(IMDCTInfo) + sizeof(SubbandInfo)));
#endif
#ifdef HELIX_TIMING
	helix_stack_paint();
#endif

	static short pcm[MAX_NCHAN * MAX_NGRAN * MAX_NSAMP];
	unsigned char *p = file;
	int bytesLeft = (int)fileSize;
	long skipped = skipId3 ? id3v2_size(file, fileSize) : 0;
	p += skipped; bytesLeft -= (int)skipped;

	long frames = 0, errFrames = 0, samples = 0, formatChanges = 0;
	long errCount[16] = {0};
	int sr = 0, nch = 0;
	unsigned long long tTotal = 0, tMin = ~0ULL, tMax = 0;
	unsigned dataBytes = 0;

	while (bytesLeft > 0) {
		int off = MP3FindSyncWord(p, bytesLeft);
		if (off < 0) break;
		p += off; bytesLeft -= off;

		unsigned char *before = p;
#ifdef HELIX_TIMING
		unsigned long long t0 = helix_timer_read();
#endif
		int err = MP3Decode(dec, &p, &bytesLeft, pcm, 0);
#ifdef HELIX_TIMING
		unsigned long long dt = helix_timer_read() - t0;
#endif
		if (err == ERR_MP3_INDATA_UNDERFLOW) break;	/* truncated last frame */
		if (err) {
			errFrames++;
			if (-err < 16) errCount[-err]++; else errCount[15]++;
			if (!quiet) fprintf(stderr, "frame %ld: err %d at offset %ld\n", frames + errFrames,
					    err, (long)(before - file));
			if (p == before) { p++; bytesLeft--; }	/* header rejected: step past */
			continue;
		}
		MP3FrameInfo fi2;
		MP3GetLastFrameInfo(dec, &fi2);
		if (fi2.layer != 3 || fi2.samprate == 0 || fi2.outputSamps <= 0) {
			/* defensive: unpatched Helix "decodes" layer 1/2 headers from false syncs */
			errFrames++; errCount[15]++;
			continue;
		}
		if (frames == 0) { sr = fi2.samprate; nch = fi2.nChans; }
		else if (fi2.samprate != sr || fi2.nChans != nch) {
			formatChanges++;
			if (!quiet) fprintf(stderr, "format change at frame %ld: %d Hz %d ch\n", frames, fi2.samprate, fi2.nChans);
			continue;	/* drop frames that don't match the first frame's format */
		}
#ifdef HELIX_TIMING
		tTotal += dt; if (dt < tMin) tMin = dt; if (dt > tMax) tMax = dt;
#endif
		frames++;
		samples += fi2.outputSamps / (fi2.nChans ? fi2.nChans : 1);
		fwrite(pcm, sizeof(short), fi2.outputSamps, fo);	/* host & targets are little-endian */
		dataBytes += fi2.outputSamps * 2;
	}

#ifdef HELIX_TIMING
	unsigned long stackUsed = helix_stack_used();
#endif
	if (!raw) {
		fseek(fo, 0, SEEK_SET);
		write_wav_header(fo, sr ? sr : 44100, nch ? nch : 2, dataBytes);
	}
	fclose(fo);
	MP3FreeDecoder(dec);
	free(file);

	printf("RESULT frames=%ld err_frames=%ld samprate=%d nch=%d samples_per_ch=%ld id3_skipped=%ld fmt_changes=%ld",
	       frames, errFrames, sr, nch, samples, skipped, formatChanges);
	for (i = 1; i < 16; i++) if (errCount[i]) printf(" err%d=%ld", -i, errCount[i]);
	printf("\n");
#ifdef HELIX_TIMING
	if (frames)
		printf("TIMING ticks_total=%llu per_frame_avg=%llu min=%llu max=%llu\n",
		       tTotal, tTotal / frames, tMin, tMax);
	printf("STACK decode_loop_high_water_bytes=%lu\n", stackUsed);
#endif
	return 0;
}
