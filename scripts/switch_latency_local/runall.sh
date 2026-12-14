#!/bin/bash
cd "$(dirname "$0")"
c="--golden /tmp/sw-golden --keys 6000000 --pre 60 --post 420 --warm 60 --threads 8 --evict-all 1"
python3 sw.py --name r1 --work /tmp/sw-run $c --snap-kbps 32768  --out r1_base       > r1.log 2>&1
python3 sw.py --name r2 --work /tmp/sw-run $c --snap-kbps 262144 --out r2_snap2g     > r2.log 2>&1
python3 sw.py --name r3 --work /tmp/sw-run $c --snap-kbps 0      --out r3_snapunl    > r3.log 2>&1
python3 sw.py --name r4 --work /tmp/sw-run $c --snap-kbps 32768 --read-slave-weight 100 --out r4_slaveread > r4.log 2>&1
python3 sw.py --name r5 --work /tmp/sw-run $c --snap-kbps 8192   --out r5_snap8m     > r5.log 2>&1
python3 sw.py --name r0 --work /tmp/sw-run --golden /tmp/sw-golden --keys 6000000 --pre 60 --post 420 --warm 60 --threads 8 --evict-all 0 --evict-successor 0 --snap-kbps 32768 --out r0_warmcache > r0.log 2>&1
echo ALLDONE > alldone
