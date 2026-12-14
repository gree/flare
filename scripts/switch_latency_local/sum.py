import csv,json,sys
def pct(v,p):
    v=sorted(v); return v[min(len(v)-1,int(len(v)*p/100))] if v else float('nan')
runs=[('r0_warmcache','R0 warm page cache, snap 32 MB/s'),('r1_base','R1 base: cache starved, master-only reads, snap 32 MB/s'),('r2_snap2g','R2 snap 262144 KB/s (2 Gbps)'),('r3_snapunl','R3 snap unlimited'),('r5_snap8m','R5 snap 8 MB/s'),('r4_slaveread','R4 slave read weight 100, snap 32 MB/s')]
for f,name in runs:
    try: m=json.load(open(f+'.json'))
    except: continue
    sw=m['switch_t']; bm=sw+m['b_master_s']; au=sw+m['a_up_s']
    rows=list(csv.DictReader(open(f+'.csv')))
    def seg(a,b):
        l=[float(r['lat_ms']) for r in rows if r['ok']=='1' and a<=float(r['t'])<b]
        e=sum(1 for r in rows if r['ok']=='0' and a<=float(r['t'])<b)
        return len(l),e,pct(l,50),pct(l,99),pct(l,99.9),max(l) if l else float('nan')
    ev=m['events']; act=[e[0] for e in ev if e[1][0][1]=='active' and e[0]>sw]
    print('##',name,' A stop->B master %.1fs'%m['b_master_s'],' rebuild prepare->active:',('%.0fs'%(act[0]-au)) if act else 'not done in %ds'%(m['args']['post']-m['a_up_s']))
    for lab,a,b in (('pre (-60..0)',sw-60,sw),('B master +0..+30',bm,bm+30),('B master +30..+120',bm+30,bm+120),('+120..end',bm+120,1e9)):
        n,e,p50,p99,p999,mx=seg(a,b); print('  %-22s n=%7d err=%6d p50=%.2f p99=%.1f p99.9=%.1f max=%.0f ms'%(lab,n,e,p50,p99,p999,mx))
    io=list(csv.DictReader(open(f+'.io.csv')))
    def rate(a,b):
        xs=[x for x in io if a<=float(x['t'])<=b]
        if len(xs)<2: return float('nan')
        return (int(xs[-1]['B_read_bytes'])-int(xs[0]['B_read_bytes']))/(float(xs[-1]['t'])-float(xs[0]['t']))/1e6
    print('  B disk read MB/s: pre %.0f  rebuild %.0f'%(rate(sw-60,sw),rate(au+5,(act[0] if act else au+200))))
