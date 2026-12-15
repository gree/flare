"""Summary of the successor-prewarm runs (sw.py --no-restart 1): the new master's disk reads and the
read (get) latency in windows after the switch, with and without prewarm.
usage: prewarm_sum.py NAME[:label] ..."""
import csv, json, sys

def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * p / 100))] if v else float('nan')

for arg in sys.argv[1:]:
    f, _, label = arg.partition(':')
    m = json.load(open(f + '.json'))
    sw = m['switch_t']
    bm = sw + m['b_master_s']
    rows = list(csv.DictReader(open(f + '.csv')))
    io = list(csv.DictReader(open(f + '.io.csv')))
    pw = m.get('prewarm')
    print('##', label or f, ' B master %.2f s after SIGTERM of A' % m['b_master_s'],
          ('| prewarm: %.1f s, %s' % (m['prewarm_wait_s'], {k: v for k, v in pw.items() if k in (
              'prewarm_state', 'prewarm_reason', 'prewarm_bytes_read', 'prewarm_bytes_skipped_cached', 'prewarm_files_done', 'prewarm_rate_kbps')}) if pw else '| no prewarm'))

    def rate(a, b):
        xs = [x for x in io if a <= float(x['t']) <= b]
        if len(xs) < 2:
            return float('nan')
        return (int(xs[-1]['B_read_bytes']) - int(xs[0]['B_read_bytes'])) / (float(xs[-1]['t']) - float(xs[0]['t'])) / 1e6

    for lab, a, b in (('pre -60..0', sw - 60, sw), ('+0..+10', bm, bm + 10), ('+10..+30', bm + 10, bm + 30), ('+30..+60', bm + 30, bm + 60), ('+0..+60', bm, bm + 60)):
        g = [float(r['lat_ms']) for r in rows if r['ok'] == '1' and r['write'] == '0' and a <= float(r['t']) < b]
        e = sum(1 for r in rows if r['ok'] == '0' and a <= float(r['t']) < b)
        print('  %-11s gets n=%7d  p50=%6.2f p99=%7.2f p99.9=%7.2f max=%7.1f ms  err=%d   B disk read %6.1f MB/s' % (
            lab, len(g), pct(g, 50), pct(g, 99), pct(g, 99.9), max(g) if g else float('nan'), e, rate(a, b)))
