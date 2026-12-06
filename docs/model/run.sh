#!/usr/bin/env bash
# Runs the Pylon protocol v2 models and their variants with ProVerif and
# prints each query's result. Needs proverif (2.x) and python3 on PATH, or:
#   nix shell nixpkgs#proverif -c docs/model/run.sh
# Each query of the handshake model runs on its own (all at once, saturation
# needs more memory than a laptop has); the slowest take some minutes and
# up to about 12 GB.
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp pylon_v2.pv pylon_v2_relay.pv "$out/"
# An attacker who takes discrete logs (a quantum computer).
sed 's/^(\*DLOG\*)$/fun dlog(G): exponent\nreduc forall x: exponent; dlog(exp(g, x)) = x./' pylon_v2.pv > "$out/pylon_v2_quantum.pv"
# The client's static key known to the attacker from the start.
sed 's/out(c, (exp(g, cs), exp(g, ss)));    (\* public keys are public \*)/out(c, (exp(g, cs), exp(g, ss), cs));/' pylon_v2.pv > "$out/pylon_v2_kci.pv"
# Version 1's bootstrap: no host key check, neither H nor the host key in the psk.
sed -e 's/(\*BIND\*) if hk = myhk then//' -e 's/(\*H\*)h,/empty,/g' -e 's/(\*HK\*)hk,/empty,/g' pylon_v2_relay.pv > "$out/pylon_v2_relay_nobind.pv"
# One file per query: the text before the first "(* Q", one query's
# comment and text, and everything from the processes on.
split() {
    python3 - "$1" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
first = s.index('(* Q')
end = s.index('(* ----------------------------------------------------------', first)
starts = [m.start() for m in re.finditer(r'\(\* Q', s[:end])]
for i, a in enumerate(starts):
    b = starts[i + 1] if i + 1 < len(starts) else end
    t = s[:first] + s[a:b] + s[end:]
    if '[reduced' in s[a:b]:
        t = t.replace('(*P1*)(phase 1; out(c, psk)) | (', '(')
        t = re.sub(r'\(\*(P1|M)\*\)\|[^\n]*\n', '', t)
    open(p[:-3] + '.q%d.pv' % (i + 1), 'w').write(t)
PY
}
for m in pylon_v2_relay pylon_v2_relay_nobind pylon_v2 pylon_v2_quantum pylon_v2_kci; do
    echo "== $m"
    split "$out/$m.pv"
    for q in "$out/$m".q*.pv; do
        proverif "$q" | grep -E '^(RESULT|Error)' || echo "(${q##*.q} did not finish)"
    done
done
