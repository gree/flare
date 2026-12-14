#!/usr/bin/env bash
# Peak memory of the operator's pod listing, before (the whole cluster's pods
# as one `-o json`) and after (`Bridge.readPlacedPods`, paged), with no
# cluster: a fake `kubectl` serves N generated pods of a web pod's size.
#
#   scripts/measure-operator-pod-list.sh [N_PODS] [KB_PER_POD]    (default 300 40)
#
# Needs flare_podlist_probe built (kjob lake build flare_podlist_probe) and python3.
# PROBE=<path to flare_podlist_probe> overrides the binary location.
# Reports the probe's own peak resident set (VmHWM: the operator side, i.e.
# the Json tree) and the size of the largest single response the fake kubectl
# handed over. A real kubectl's own memory (its decoded objects of one call)
# is NOT measured here; paging bounds it the same way (one page per call).
set -euo pipefail
N=${1:-300}; KB=${2:-40}
PAGE=50
here=$(cd "$(dirname "$0")/.." && pwd)
PROBE=${PROBE:-$(find "$here/flare_operator/.lake" /build/jobs -name flare_podlist_probe -type f 2>/dev/null | head -1 || true)}
[ -x "$PROBE" ] || { echo "flare_podlist_probe not built" >&2; exit 2; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
python3 - "$d" "$N" "$KB" "$PAGE" <<'PY'
import json, sys
d, n, kb, page = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
def pod(i):
    return {"metadata": {"name": f"web-{i}", "namespace": "web", "labels": {"app": "web"},
                         "annotations": {f"a{j}": "x" * 1000 for j in range(kb)},
                         "uid": f"u{i}"},
            "spec": {"nodeName": f"node-{i % 20}",
                     "containers": [{"name": "c", "image": "busybox",
                                     "env": [{"name": f"E{j}", "value": "y" * 200} for j in range(10)],
                                     "resources": {"requests": {"cpu": "10m", "memory": "16Mi"}}}]},
            "status": {"phase": "Running"}}
items = [pod(i) for i in range(n)]
json.dump({"items": items, "metadata": {}}, open(f"{d}/all.json", "w"))
pages = [items[i:i + page] for i in range(0, len(items), page)] or [[]]
for k, p in enumerate(pages):
    meta = {"continue": f"page{k + 1}"} if k + 1 < len(pages) else {}
    json.dump({"items": p, "metadata": meta}, open(f"{d}/page{k}.json", "w"))
PY
mkdir "$d/bin"
cat > "$d/bin/kubectl" <<FAKE
#!/usr/bin/env bash
# fake kubectl: \`get pods -A -o json\` = everything; \`get --raw <path>\` = the page of its continue token
f="$d/all.json"
if [ "\$1" = get ] && [ "\$2" = --raw ]; then
  tok=\$(printf '%s' "\$3" | sed -n 's/.*[&?]continue=\\([^&]*\\).*/\\1/p')
  f="$d/\${tok:-page0}.json"
fi
stat -c %s "\$f" >> "$d/kubectl.bytes"
exec cat "\$f"
FAKE
chmod +x "$d/bin/kubectl"
echo "pods=$N size/pod=$(( $(stat -c %s "$d/all.json") / N )) B  whole list=$(stat -c %s "$d/all.json") B  page=$PAGE pods"
for mode in old new; do
  : > "$d/kubectl.bytes"
  out=$(PATH="$d/bin:$PATH" "$PROBE" "$mode")
  echo "[$mode] $(echo "$out" | tr '\n' ' ')  largest single kubectl response: $(sort -n "$d/kubectl.bytes" | tail -1 | tr -d '\n') B"
done
