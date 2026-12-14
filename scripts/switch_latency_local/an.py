import sys, csv
import statistics
def pct(v,p):
    v=sorted(v); 
    if not v: return float('nan')
    return v[min(len(v)-1,int(len(v)*p/100.0))]
def main(f, sw, bucket):
    rows=list(csv.DictReader(open(f)))
    t=[float(r['t']) for r in rows]; l=[float(r['lat_ms']) for r in rows]; w=[int(r['write']) for r in rows]; ok=[int(r['ok']) for r in rows]
    print("bucket(s rel. switch)  n   err  p50  p99  p99.9  max (ms)   [reads p99 | writes p99]")
    lo=int(min(t)-sw)//bucket*bucket; hi=int(max(t)-sw)
    b=lo
    while b<=hi:
        allidx=[i for i in range(len(t)) if b<=t[i]-sw<b+bucket]; nerr=sum(1 for i in allidx if not ok[i]); idx=[i for i in allidx if ok[i]]
        if idx:
            v=[l[i] for i in idx]; rd=[l[i] for i in idx if not w[i]]; wr=[l[i] for i in idx if w[i]]
            print("%+5d..%+5d %7d %4d %6.2f %7.2f %8.2f %8.1f   [%7.2f | %7.2f]"%(b,b+bucket,len(idx),nerr,pct(v,50),pct(v,99),pct(v,99.9),max(v),pct(rd,99),pct(wr,99)))
        b+=bucket
if __name__=="__main__":
    import json
    f=sys.argv[1]; meta=json.load(open(f.replace('.csv','.json')))
    main(f, meta['switch_t'], int(sys.argv[2]) if len(sys.argv)>2 else 10)
