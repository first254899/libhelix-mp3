#!/usr/bin/env python3
"""Decode every vector with Helix (host build) and ffmpeg's float decoder, align, and score.

Pass criteria (per channel, decodable vectors):
  * SNR vs ffmpeg mp3float >= 60 dB              (brief's threshold; signals are -6 dBFS)
  * RMS error <= -77.0 dBFS                       (ISO/IEC 11172-4 "limited accuracy":
                                                   rms < 2^-11/sqrt(12) of full scale)
  * channels not swapped: own-channel SNR exceeds swapped-channel SNR by >= 20 dB (L/R vectors)
  * sine vectors: FFT peak within 2 bins of the generated tone
  * silence: max |sample| <= 1 LSB
  * ISO "full accuracy" (rms < 2^-15/sqrt(12) = -101.1 dBFS and max err <= 2^-14 = 2 LSB) is
    reported for information only: a 16-bit output alone adds ~-101 dBFS of rounding noise.
Robustness vectors: decoder must exit 0 under ASan+UBSan (checked by run_tests.sh) and
truncated file must match the reference on the decoded prefix.
"""
import json, os, subprocess, sys, wave
import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELIX = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, 'build/host/decode')
V = os.path.join(ROOT, 'vectors'); O = os.path.join(ROOT, 'out'); os.makedirs(O, exist_ok=True)

# name -> expected tone(s) per channel (None = no tone check), kind
VEC = {
 'm1_44k_128_js_sine':   dict(tones=[1000, 1000]),
 'm1_48k_192_st_sine':   dict(tones=[1000, 1000]),
 'm1_44k_320_js_sweep':  dict(),
 'm1_44k_vbr_noise':     dict(),
 'm1_44k_vbr_trans':     dict(),
 'm1_44k_192_st_lr':     dict(tones=[440, 1000], lr=True),
 'm1_44k_128_js_lr':     dict(tones=[440, 1000], lr=True),
 'm1_44k_128_dual_lr':   dict(tones=[440, 1000], lr=True),
 'm1_44k_128_mono_sine': dict(tones=[1000]),
 'm1_44k_128_silence':   dict(silence=True),
 'm1_44k_256_st_noise':  dict(),
 'm2_22k_64_js_sine':    dict(tones=[1000, 1000]),
 'm2_24k_vbr_sweep':     dict(),
 'm2_24k_32_mono_sine':  dict(tones=[1000]),
 'm25_8k_16_mono_sine':  dict(tones=[1000]),
 'm25_11k_32_st_lr':     dict(tones=[300, 700], lr=True),
 'm25_11k_24_js_sine':   dict(tones=[1000, 1000]),
 'm1_44k_128_id3v2_sine': dict(tones=[1000, 1000]),
 'bad_truncated':        dict(tones=[1000, 1000], truncated=True),
}

def run_helix(name, extra=()):
    out = os.path.join(O, name + '.wav')
    r = subprocess.run([HELIX, '-q', *extra, os.path.join(V, name + '.mp3'), out],
                       capture_output=True, text=True)
    line = [l for l in r.stdout.splitlines() if l.startswith('RESULT')]
    info = dict(kv.split('=') for kv in line[0].split()[1:]) if line else {}
    with wave.open(out) as w:
        nch, sr = w.getnchannels(), w.getframerate()
        x = np.frombuffer(w.readframes(w.getnframes()), '<i2').astype(np.float64) / 32768.0
    return r.returncode, info, sr, x.reshape(-1, nch) if nch else x

def run_ref(name):
    p = os.path.join(V, name + '.mp3')
    pr = json.loads(subprocess.run(['ffprobe', '-v', 'error', '-show_streams', '-select_streams', 'a:0',
                                    '-of', 'json', p], capture_output=True, text=True).stdout)['streams'][0]
    nch, sr = int(pr['channels']), int(pr['sample_rate'])
    # skip_manual: do not apply LAME gapless trimming, so alignment is a pure frame offset
    raw = subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-flags2', '+skip_manual', '-c:a', 'mp3float',
                          '-i', p, '-f', 'f32le', '-'], capture_output=True).stdout
    y = np.frombuffer(raw, '<f4').astype(np.float64)
    return sr, y[: len(y) // nch * nch].reshape(-1, nch)

def best_lag(h, r, maxlag):
    """lag L such that h[n+L] ~ r[n]; minimise error energy over all channels via FFT xcorr."""
    n = len(h) + len(r)
    nfft = 1 << (n - 1).bit_length()
    score = np.zeros(nfft)
    for c in range(h.shape[1]):
        score += np.fft.irfft(np.fft.rfft(h[:, c], nfft) * np.conj(np.fft.rfft(r[:, c], nfft)), nfft)
    lags = np.r_[0:maxlag + 1, -maxlag:0]
    return int(lags[np.argmax(score[lags])])

def db(x): return 10 * np.log10(x) if x > 0 else -np.inf

def peak_hz(x, sr):
    w = np.hanning(len(x)); X = np.abs(np.fft.rfft(x * w)); k = int(np.argmax(X[1:]) + 1)
    return k * sr / len(x), sr / len(x)

rows, allpass = [], True
for name, exp in VEC.items():
    rc, info, sr, h = run_helix(name)
    rsr, r = run_ref(name)
    res = dict(name=name, rc=rc, frames=info.get('frames'), errs=info.get('err_frames'), sr=sr)
    checks = {}
    checks['format'] = (sr == rsr and h.shape[1] == r.shape[1])
    if not checks['format'] or len(h) == 0:
        res.update(checks=checks, ok=False); rows.append(res); allpass = False; continue
    lag = best_lag(h, r, 3 * 1152)
    res['lag'] = lag
    if lag >= 0: hh, rr = h[lag:], r
    else: hh, rr = h, r[-lag:]
    m = min(len(hh), len(rr)); hh, rr = hh[:m], np.clip(rr[:m], -1.0, 32767 / 32768)
    snr, rms_dbfs, maxlsb, swap = [], [], [], []
    for c in range(h.shape[1]):
        e = hh[:, c] - rr[:, c]
        snr.append(db(np.sum(rr[:, c] ** 2) / np.sum(e ** 2)) if np.any(e) else np.inf)
        rms_dbfs.append(db(np.mean(e ** 2)))
        maxlsb.append(float(np.max(np.abs(e)) * 32768))
        if h.shape[1] == 2:
            es = hh[:, c] - rr[:, 1 - c]
            swap.append(db(np.sum(rr[:, 1 - c] ** 2) / np.sum(es ** 2)) if np.any(es) else np.inf)
    # floor of an ideal decoder that rounds ffmpeg's float output to 16 bits
    ideal = np.clip(np.round(rr * 32768), -32768, 32767) / 32768 - rr
    res['ideal16_rms_dbfs'] = db(float(np.mean(ideal ** 2)))
    res.update(snr=snr, rms_dbfs=rms_dbfs, max_lsb=maxlsb)
    if exp.get('silence'):
        checks['silence<=1LSB'] = max(float(np.max(np.abs(h[:, c]))) * 32768 for c in range(h.shape[1])) <= 1.0
    else:
        checks['snr>=60dB'] = min(snr) >= 60
        checks['rms<=-77dBFS'] = max(rms_dbfs) <= -77.0
    res['iso_full_accuracy'] = bool(max(rms_dbfs) < 20 * np.log10(2 ** -15 / np.sqrt(12)) and max(maxlsb) <= 2.0)
    if exp.get('lr'):
        res['swap_snr'] = swap
        checks['LR_not_swapped'] = all(snr[c] >= swap[c] + 20 for c in range(2))
    if exp.get('tones'):
        pk = []
        for c, f0 in enumerate(exp['tones']):
            f, binw = peak_hz(hh[:, c], sr); pk.append(round(f, 2))
            checks[f'peak_ch{c}={f0}Hz'] = abs(f - f0) <= 2 * binw
        res['peaks_hz'] = pk
    if exp.get('truncated'):
        full = run_helix('m1_44k_128_js_sine')[3]
        checks['prefix_bitexact_vs_full'] = bool(np.array_equal(h, full[:len(h)]))
    res['checks'] = checks; res['ok'] = all(checks.values()) and rc == 0
    allpass &= res['ok']; rows.append(res)

# informational: ID3v2 file decoded WITHOUT skipping the tag
rc, info, sr, h = run_helix('m1_44k_128_id3v2_sine', ['--no-id3'])
id3_noskip = dict(rc=rc, **info)

fmt = lambda v: ' / '.join('%.1f' % x for x in v)
print('%-24s %-4s %6s %5s %5s %-13s %-15s %-7s %-9s %s' % ('vector', 'res', 'frames', 'errs', 'lag', 'SNR dB L/R', 'RMS err dBFS', 'ideal16', 'maxLSB', 'notes'))
for r_ in rows:
    if 'snr' not in r_:
        print('%-24s FAIL %s' % (r_['name'], r_['checks'])); continue
    notes = []
    if 'peaks_hz' in r_: notes.append('peak=' + '/'.join(str(p) for p in r_['peaks_hz']))
    if 'swap_snr' in r_: notes.append('swapSNR=' + fmt(r_['swap_snr']))
    notes.append('ISOfull=' + ('y' if r_['iso_full_accuracy'] else 'n'))
    failed = [k for k, v in r_['checks'].items() if not v]
    if failed: notes.append('FAILED:' + ','.join(failed))
    print('%-24s %-4s %6s %5s %5d %-13s %-15s %-7.1f %-9s %s' % (r_['name'], 'PASS' if r_['ok'] else 'FAIL', r_['frames'], r_['errs'],
          r_['lag'], fmt(r_['snr']), fmt(r_['rms_dbfs']), r_['ideal16_rms_dbfs'], fmt(r_['max_lsb']), ' '.join(notes)))
print('INFO id3v2 file with --no-id3 (tag not skipped):', id3_noskip)
json.dump(dict(rows=rows, id3_noskip=id3_noskip), open(os.path.join(O, 'results.json'), 'w'), indent=1, default=float)
print('OVERALL', 'PASS' if allpass else 'FAIL')
sys.exit(0 if allpass else 1)
