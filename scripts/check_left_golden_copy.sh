#!/bin/sh
# The operator's unit test reads a copy of the old master continuation's golden digest file (the Lean
# build sees only flare_operator/). The two files must be byte for byte equal; regenerate both with
#   python3 test/lib/gen_left_digest_golden.py test/lib/left_digest_golden.txt flare_operator/FlareOperatorTests/left_digest_golden.txt
cd "$(dirname "$0")/.." || exit 2
cmp test/lib/left_digest_golden.txt flare_operator/FlareOperatorTests/left_digest_golden.txt \
	|| { echo "left_digest_golden.txt: the operator's copy differs from test/lib's" >&2; exit 1; }
