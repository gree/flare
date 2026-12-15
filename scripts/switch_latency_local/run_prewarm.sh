#!/bin/bash
# Successor prewarm, with and without (needs /tmp/pw/golden from `sw.py --prep 1`, FLARED = a flared with `prewarm`).
# The old master stays down after the switch (--no-restart): the new master's own reads, no rebuild.
cd "$(dirname "$0")"
FLARED=${FLARED:?path of flared}
D=${D:-/tmp/pw}
c="--golden $D/golden --keys 4000000 --pre 60 --post 60 --warm 60 --threads 8 --evict-all 0 --evict-successor 1 --no-restart 1 --snap-kbps 0 --flared $FLARED"
python3 sw.py --name base1 --work $D/run $c --out $D/base1 > $D/base1.log 2>&1
python3 sw.py --name pw1 --work $D/run $c --prewarm 1 --prewarm-mb 2048 --out $D/pw1 > $D/pw1.log 2>&1
python3 sw.py --name base2 --work $D/run $c --out $D/base2 > $D/base2.log 2>&1
python3 sw.py --name pwfull --work $D/run $c --prewarm 1 --prewarm-mb 5000 --prewarm-kbps 131072 --out $D/pwfull > $D/pwfull.log 2>&1
echo ALLDONE > $D/alldone
