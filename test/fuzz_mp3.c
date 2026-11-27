/* libFuzzer target: feed arbitrary bytes through the same loop as test/decode.c */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "mp3dec.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	static short pcm[MAX_NCHAN * MAX_NGRAN * MAX_NSAMP];
	if (size > 1 << 20) return 0;
	unsigned char *buf = (unsigned char *)malloc(size ? size : 1);	/* exact size: ASan sees over-reads */
	memcpy(buf, data, size);
	HMP3Decoder dec = MP3InitDecoder();
	unsigned char *p = buf;
	int left = (int)size, guard = 0;
	while (left > 0 && guard++ < 100000) {
		int off = MP3FindSyncWord(p, left);
		if (off < 0) break;
		p += off; left -= off;
		unsigned char *before = p;
		int err = MP3Decode(dec, &p, &left, pcm, 0);
		if (err == ERR_MP3_INDATA_UNDERFLOW) break;
		if (err && p == before) { p++; left--; }
		if (!err) { MP3FrameInfo fi; MP3GetLastFrameInfo(dec, &fi); }
	}
	MP3FreeDecoder(dec);
	free(buf);
	return 0;
}
