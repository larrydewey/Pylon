#!/usr/bin/env bash
# Interoperability tests of the pylon CLI against OpenSSH's sshd (SPEC 16).
#
# Starts an unprivileged-port sshd on 127.0.0.1 with fresh keys for every
# case, restricted to one cipher / host key / user key at a time, and
# checks both what must work and what must be refused.
#
#   tests/interop.sh [path/to/pylon]
#
# Needs: sshd, ssh-keygen, ssh-agent, ssh-add (OpenSSH >= 9.6).
set -uo pipefail

PYLON="$(cd "$(dirname "${1:-build/pylon}")" && pwd)/$(basename "${1:-build/pylon}")"
HOSTILE="$(cd "$(dirname "$0")" && pwd)/hostile_server.py"
SSHD="$(command -v sshd || echo /usr/sbin/sshd)"
WORK="$(mktemp -d)"
PORT=$((20000 + RANDOM % 20000))
PASS=0
FAIL=0
trap 'kill $(cat "$WORK"/sshd.pid "$WORK"/target.pid "$WORK"/dns.pid "$WORK"/delay.pid 2>/dev/null) 2>/dev/null; kill $SSH_AGENT_PID 2>/dev/null; rm -rf "$WORK"' EXIT

cd "$WORK"
for t in ed25519 ecdsa rsa; do
    ssh-keygen -q -t $t -N '' -f host_$t
    ssh-keygen -q -t $t -N '' -f user_$t
done
ssh-keygen -q -t ed25519 -N '' -f host_other
cat user_*.pub > authorized_keys
chmod 600 authorized_keys
mkdir -p /run/sshd 2>/dev/null || true
export PYLON_HOME="$WORK/pylon"
# pylond serves a bootstrap only for an SSH host key of its host's (SPEC
# 9.7); the test sshd's keys are these, not /etc/ssh's.
export PYLON_TEST_HOST_KEYS="$WORK/host_ed25519.pub:$WORK/host_ecdsa.pub:$WORK/host_rsa.pub"
USER_NAME="$(id -un)"
# IPv6 loopback: sshd listens on ::1 too when the system has it.
HAVE6=0
python3 -c "import socket; socket.socket(socket.AF_INET6).bind(('::1', 0))" 2>/dev/null && HAVE6=1

start_sshd() {   # extra sshd options...
    kill "$(cat sshd.pid 2>/dev/null)" 2>/dev/null; sleep 0.3
    cat > sshd_config <<EOF
Port $PORT
ListenAddress 127.0.0.1
$([ "$HAVE6" = 1 ] && echo "ListenAddress ::1")
PidFile $WORK/sshd.pid
AuthorizedKeysFile ${AKF:-$WORK/authorized_keys}
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
StrictModes no
UsePAM no
Subsystem sftp internal-sftp
LogLevel DEBUG1
EOF
    printf '%s\n' "$@" >> sshd_config
    "$SSHD" -f sshd_config -E "$WORK/sshd.log" || { echo "sshd failed to start"; exit 1; }
    sleep 0.5
}

fp() { ssh-keygen -lf "$1" | cut -d' ' -f2; }

# The seccomp mode of the process holding the listening socket on 127.0.0.1:$1.
listener_seccomp() {
    local hex ino p; hex=$(printf '%04X' "$1")
    ino=$(awk -v a="0100007F:$hex" '$2 == a && $4 == "0A" { print $10 }' /proc/net/tcp | head -1)
    [ -n "$ino" ] || return 1
    for p in /proc/[0-9]*; do
        if ls -l "$p/fd" 2>/dev/null | grep -q "socket:\[$ino\]"; then grep '^Seccomp:' "$p/status"; return 0; fi
    done
    return 1
}

check() {   # name expected-exit expected-output-substring command...
    local name="$1" want="$2" grepfor="$3"; shift 3
    # ONLY=REGEX runs just the matching checks (pinning always runs).
    if [ -n "${ONLY:-}" ] && ! grep -qE -- "$ONLY|pin accepts" <<<"$name"; then return 0; fi
    local out; out="$("$@" 2>&1)"; local got=$?
    if [ "$got" = "$want" ] && { [ -z "$grepfor" ] || grep -q -- "$grepfor" <<<"$out"; }; then
        PASS=$((PASS + 1)); echo "ok   $name"
    else
        FAIL=$((FAIL + 1)); echo "FAIL $name (exit $got, want $want)"; sed 's/^/     | /' <<<"$out"
    fi
}

eval "$(ssh-agent -a "$WORK/agent.sock")" > /dev/null

# --- host trust ------------------------------------------------------------
start_sshd "HostKey $WORK/host_ed25519"
ssh-add -q user_ed25519
check "unpinned host is refused before auth"  1 "does not trust a key on first use" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "pin refuses a wrong fingerprint"        1 "NOT pinned" \
    "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_other.pub)"
check "pin accepts the out-of-band fingerprint" 0 "pinned" \
    "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ed25519.pub)"
check "pin: the pins are the owner's alone (0600)" 0 "600" \
    stat -c %a "$PYLON_HOME/known_hosts"
check "pin: the pin history is the owner's alone too (0600)" 0 "600" \
    stat -c %a "$PYLON_HOME/pin_history"
check "exec, stdout and exit status"           7 "hello" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" 'echo hello; exit 7'
check "used publickey-hostbound"               0 "" \
    grep -q "method publickey-hostbound-v00@openssh.com" sshd.log

# --- host key change ---------------------------------------------------------
start_sshd "HostKey $WORK/host_other"
check "changed host key is refused"            1 "HOST KEY HAS CHANGED" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "the refusal names the old pin and its date" 1 "Pinned: $(fp host_ed25519.pub) on $(date -u +%Y-%m-%d)" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "re-pinning replaces the old key"         0 "pinned" \
    "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_other.pub)"
check "the new key works"                       0 "after-repin" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo after-repin"
start_sshd "HostKey $WORK/host_ed25519"
check "the replaced key is no longer trusted"   1 "HOST KEY HAS CHANGED" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "pin history records the change"         0 "re-pinned 127.0.0.1:$PORT $(fp host_other.pub) replacing $(fp host_ed25519.pub)" \
    "$PYLON" history 127.0.0.1:$PORT
check "pin history records refusals"           0 "refused 127.0.0.1:$PORT $(fp host_other.pub)" \
    "$PYLON" history 127.0.0.1:$PORT
"$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ed25519.pub)" > /dev/null

# --- ciphers -----------------------------------------------------------------
for c in chacha20-poly1305@openssh.com aes256-gcm@openssh.com aes128-gcm@openssh.com; do
    start_sshd "HostKey $WORK/host_ed25519" "Ciphers $c"
    check "cipher $c"                          0 "x$c" \
        "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo x$c"
done
start_sshd "HostKey $WORK/host_ed25519" "Ciphers aes256-ctr" "MACs hmac-sha2-256-etm@openssh.com"
check "non-AEAD cipher is refused"             1 "no common AEAD cipher" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true

# --- key exchange ------------------------------------------------------------
start_sshd "HostKey $WORK/host_ed25519" "KexAlgorithms diffie-hellman-group14-sha256"
check "finite-field DH is refused"             1 "no common key exchange" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true

# --- host key types ----------------------------------------------------------
for t in ecdsa rsa; do
    start_sshd "HostKey $WORK/host_$t"
    "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_$t.pub)" > /dev/null
    check "host key $t"                        0 "host-$t" \
        "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo host-$t"
done
start_sshd "HostKey $WORK/host_ed25519"
"$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ed25519.pub)" > /dev/null

# --- host certificates (SPEC 6.1.1), with no pins at all ----------------------
ssh-keygen -q -t ed25519 -N '' -f host_ca; ssh-keygen -q -t ed25519 -N '' -f other_ca
for v in good wrongname expired untrusted; do cp host_ecdsa host_cert_$v; cp host_ecdsa.pub host_cert_$v.pub; done
ssh-keygen -q -s host_ca -I good -h -n 127.0.0.1 -V -5m:+1h host_cert_good.pub
ssh-keygen -q -s host_ca -I wrong -h -n other.example -V -5m:+1h host_cert_wrongname.pub
ssh-keygen -q -s host_ca -I old -h -n 127.0.0.1 -V -2h:-1h host_cert_expired.pub
ssh-keygen -q -s other_ca -I other -h -n 127.0.0.1 -V -5m:+1h host_cert_untrusted.pub
CAH="$WORK/ca_home"; mkdir -p "$CAH"
start_sshd "HostKey $WORK/host_cert_good" "HostCertificate $WORK/host_cert_good-cert.pub"
check "certificate: refused while no CA is trusted" 1 "does not trust a key on first use" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "certificate: a CA for another domain does not count" 0 "trusting" \
    env PYLON_HOME="$CAH" "$PYLON" ca '*.example.org' "$(cat host_ca.pub)"
check "certificate: still refused" 1 "does not trust a key on first use" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "certificate: trust the CA for this host" 0 "trusting" \
    env PYLON_HOME="$CAH" "$PYLON" ca 127.0.0.1 "$(cat host_ca.pub)"
check "certificate: accepted without a pin" 0 "via-cert" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo via-cert"
start_sshd "HostKey $WORK/host_cert_wrongname" "HostCertificate $WORK/host_cert_wrongname-cert.pub"
check "certificate: for another name is refused" 1 "not for 127.0.0.1" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
start_sshd "HostKey $WORK/host_cert_expired" "HostCertificate $WORK/host_cert_expired-cert.pub"
check "certificate: expired is refused" 1 "expired" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
start_sshd "HostKey $WORK/host_cert_untrusted" "HostCertificate $WORK/host_cert_untrusted-cert.pub"
check "certificate: from an untrusted CA is refused" 1 "CA you do not trust" \
    env PYLON_HOME="$CAH" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true

# A trusted CA does not override a pin (SPEC 6.1, 6.2): a valid
# certificate for a key other than the pinned one is a changed key.
CAP="$WORK/ca_pinned_home"; mkdir -p "$CAP"
env PYLON_HOME="$CAP" "$PYLON" ca 127.0.0.1 "$(cat host_ca.pub)" > /dev/null
start_sshd "HostKey $WORK/host_ed25519"
check "certificate: pin a plain key with the CA trusted" 0 "pinned" \
    env PYLON_HOME="$CAP" "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ed25519.pub)"
start_sshd "HostKey $WORK/host_cert_good" "HostCertificate $WORK/host_cert_good-cert.pub"
check "certificate: a valid one for another key does not override the pin" 1 "HOST KEY HAS CHANGED" \
    env PYLON_HOME="$CAP" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo via-cert-over-pin"
check "certificate: the override attempt is in the history" 0 "refused 127.0.0.1:$PORT $(fp host_ecdsa.pub)" \
    env PYLON_HOME="$CAP" "$PYLON" history 127.0.0.1:$PORT
check "certificate: re-pin the certified key out of band" 0 "pinned" \
    env PYLON_HOME="$CAP" "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ecdsa.pub)"
check "certificate: accepted once its key is pinned" 0 "via-cert-pinned" \
    env PYLON_HOME="$CAP" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo via-cert-pinned"
start_sshd "HostKey $WORK/host_ed25519"

# --- SSHFP with DNSSEC (SPEC 6.1.2), no pins ----------------------------------
# tests/dnssec_zone.py serves a test root and a signed zone localhost. with
# the host's SSHFP records; Pylon validates from that root's DS (the test
# anchor) down. Each mode gets a fresh PYLON_HOME.
dns_server() {   # mode
    kill "$(cat dns.pid 2>/dev/null)" 2>/dev/null; rm -f dns.port
    python3 "$(dirname "$HOSTILE")/dnssec_zone.py" serve "$WORK/dns.port" "$WORK/dns.anchor" "$WORK/dns.sshfp" "$1" & echo $! > dns.pid
    for _ in $(seq 50); do [ -f dns.port ] && break; sleep 0.1; done
    DNSH="$WORK/dns_home_$1"; rm -rf "$DNSH"
}
dns() { env PYLON_HOME="$DNSH" PYLON_DNS="127.0.0.1:$(cat dns.port)" PYLON_TEST_DNSSEC_ANCHOR="$(cat dns.anchor)" "$@"; }
ssh-keygen -r localhost -f host_ed25519.pub > dns.sshfp
dns_server secure
check "sshfp: the records validate from the test root" 0 "SHA-256 record(s) for localhost. (secure" \
    dns "$PYLON" sshfp localhost
check "sshfp: the test anchor is ignored unless every resolver is loopback" 1 "ignoring PYLON_TEST_DNSSEC_ANCHOR" \
    env PYLON_HOME="$DNSH" PYLON_DNS="127.0.0.1:$(cat dns.port),192.0.2.1:53" PYLON_TEST_DNSSEC_ANCHOR="$(cat dns.anchor)" "$PYLON" -p $PORT "$USER_NAME@localhost" true
# Through a jump host the name is the jump host's to resolve: SSHFP
# records validated here do not let a key in.
dns "$PYLON" pin -p $PORT 127.0.0.1 "$(fp host_ed25519.pub)" > /dev/null
check "sshfp: never through a jump host (it resolves the name)" 1 "does not trust a key on first use" \
    dns "$PYLON" -J "$USER_NAME@127.0.0.1:$PORT" -p $PORT "$USER_NAME@localhost" true
rm -rf "$DNSH"
check "sshfp: an unpinned host is accepted through them, and pinned" 0 "matches its DNSSEC-validated SSHFP record" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" "echo via-sshfp"
check "sshfp: the pin is recorded with its source" 0 "sshfp localhost:$PORT $(fp host_ed25519.pub) DNSSEC-validated in localhost." \
    dns "$PYLON" history localhost:$PORT
check "sshfp: the next connection uses the pin" 0 "pinned-now" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" "echo pinned-now"
start_sshd "HostKey $WORK/host_other"
check "sshfp: a pinned host's changed key is refused even with DNS" 1 "HOST KEY HAS CHANGED" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" true
dns_server secure
check "sshfp: a key the records do not name is refused" 1 "DOES NOT MATCH THE HOST'S DNSSEC-SIGNED SSHFP" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" true
start_sshd "HostKey $WORK/host_ed25519"
dns_server tc
check "sshfp: truncated UDP answers are asked again over TCP" 0 "via-tcp" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" "echo via-tcp"
dns_server bogus
check "sshfp: bogus signatures are refused and shown" 1 "BOGUS (the SSHFP RRset of localhost.: its signature does not verify)" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" true
dns_server insecure
check "sshfp: an unsigned zone never pins" 1 "insecure (the delegation to localhost. is not signed" \
    dns "$PYLON" -p $PORT "$USER_NAME@localhost" true
check "sshfp: and nothing was pinned" 1 "" \
    dns "$PYLON" history localhost:$PORT
check "sshfp: no resolver answering is indeterminate" 1 "indeterminate (no usable answer" \
    env PYLON_HOME="$DNSH" PYLON_DNS="127.0.0.1:9" PYLON_TEST_DNSSEC_ANCHOR="$(cat dns.anchor)" "$PYLON" -p $PORT "$USER_NAME@localhost" true
kill "$(cat dns.pid)" 2>/dev/null; rm -f dns.pid

# --- out-of-band pinning forms (SPEC 6.1.4) ----------------------------------
OOBH="$WORK/oob_home"
check "out-of-band: an ssh-keygen -lf line as one argument" 0 "pinned 127.0.0.1:$PORT" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT 127.0.0.1 "$(ssh-keygen -lf host_ed25519.pub)"
check "out-of-band: several lines on standard input" 0 "pinned 127.0.0.1:$PORT" \
    bash -c "cat host_rsa.pub host_ed25519.pub | ssh-keygen -lf - | env PYLON_HOME='$OOBH' '$PYLON' pin -p $PORT 127.0.0.1 -"
check "out-of-band: lines that do not name the key" 1 "every fingerprint you gave" \
    bash -c "cat host_rsa.pub host_other.pub | ssh-keygen -lf - | env PYLON_HOME='$OOBH' '$PYLON' pin -p $PORT 127.0.0.1 -"
check "out-of-band: MD5 is refused" 2 "MD5 fingerprints are not accepted" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT 127.0.0.1 "$(ssh-keygen -E md5 -lf host_ed25519.pub)"
check "out-of-band: the QR payload" 0 "pinned 127.0.0.1:$PORT" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT "pylon-hostkey/1 127.0.0.1:$PORT $(fp host_rsa.pub) $(fp host_ed25519.pub)"
check "out-of-band: a payload for another host" 1 "That payload is for other.example" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT 127.0.0.1 "pylon-hostkey/1 other.example $(fp host_ed25519.pub)"
check "out-of-band: a payload for another port" 1 "That payload is for port" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT "pylon-hostkey/1 127.0.0.1:1 $(fp host_ed25519.pub)"
check "out-of-band: a payload without a port is for port 22" 1 "That payload is for port 22" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT "pylon-hostkey/1 127.0.0.1 $(fp host_ed25519.pub)"
check "out-of-band: a payload without the host's key" 1 "NOT pinned" \
    env PYLON_HOME="$OOBH" "$PYLON" pin -p $PORT "pylon-hostkey/1 127.0.0.1:$PORT $(fp host_other.pub)"

# --- user key types ----------------------------------------------------------
start_sshd "HostKey $WORK/host_ed25519"
for t in ecdsa rsa; do
    ssh-add -q -D; ssh-add -q user_$t
    check "user key $t"                        0 "user-$t" \
        "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo user-$t"
done
check "rsa user key signs with rsa-sha2-512"   0 "" \
    grep -q "pkalg rsa-sha2-512" sshd.log

# --- large output (window adjust, many packets) ------------------------------
ssh-add -q -D; ssh-add -q user_ed25519
check "4 MiB of output"                        0 "4194304" \
    bash -c "'$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'head -c 4194304 /dev/zero' | wc -c"

# --- rekeying started by Pylon (SPEC 5) ---------------------------------------
# Test hooks lower the limits (PYLON_TEST_SSH_REKEY_BYTES / _PACKETS / _SECS)
# so that Pylon must start rekeys itself: OpenSSH starts none at these sizes.
# sshd logs a kex the client started as its KEXINIT received, then its own
# sent (the first exchange is the other way round); the data must survive.
# Against this sshd and, when it is another build, the system's (OpenSSH 9.6
# here: curve25519 instead of the post-quantum hybrid).
head -c 4194304 /dev/urandom > rk.bin; RKSUM="$(sha256sum rk.bin | cut -d' ' -f1)"
mkdir -p rkwww && cp rk.bin rkwww/
RKW=$((PORT + 17)); RKL=$((PORT + 18))
( cd rkwww && exec python3 -m http.server $RKW --bind 127.0.0.1 ) > /dev/null 2>&1 & RKWEB=$!
rekeyed() {   # log at-least: kex exchanges the client started, per sshd's log
    local n; n=$(awk '/SSH2_MSG_KEXINIT received/ { r = 1; next } /SSH2_MSG_KEXINIT sent/ && r { n++ } { r = 0 } END { print n + 0 }' "$1")
    echo "$n client-initiated rekeys in $(basename "$1")"
    [ "$n" -ge "$2" ]
}
rekey_suite() {   # label
    start_sshd "HostKey $WORK/host_ed25519"
    : > sshd.log
    check "rekey ($1): 4 MiB of output intact (byte limit)" 0 "$RKSUM" \
        bash -c "PYLON_TEST_SSH_REKEY_BYTES=262144 '$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'cat $WORK/rk.bin' | sha256sum"
    check "rekey ($1): Pylon started the rekeys"   0 "" rekeyed sshd.log 2
    : > sshd.log; rm -f "$WORK/rk_up.bin"
    check "rekey ($1): SFTP put of 4 MiB (byte limit)" 0 "4194304 bytes" \
        env PYLON_TEST_SSH_REKEY_BYTES=262144 "$PYLON" put -p $PORT rk.bin "$USER_NAME@127.0.0.1:$WORK/rk_up.bin"
    check "rekey ($1): the server has the same bytes" 0 "$RKSUM" sha256sum "$WORK/rk_up.bin"
    check "rekey ($1): Pylon started rekeys while sending" 0 "" rekeyed sshd.log 8
    : > sshd.log
    check "rekey ($1): packet limit, output intact" 0 "$RKSUM" \
        bash -c "PYLON_TEST_SSH_REKEY_PACKETS=40 '$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'cat $WORK/rk.bin' | sha256sum"
    check "rekey ($1): Pylon started rekeys at the packet limit" 0 "" rekeyed sshd.log 2
    : > sshd.log
    check "rekey ($1): time limit"                 0 "a b c" \
        bash -c "PYLON_TEST_SSH_REKEY_SECS=1 '$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'echo a; sleep 1.5; echo b; sleep 1.5; echo c' | tr '\n' ' '"
    check "rekey ($1): Pylon started rekeys after a second" 0 "" rekeyed sshd.log 2
    : > sshd.log
    PYLON_TEST_SSH_REKEY_BYTES=262144 "$PYLON" -p $PORT -N -L $RKL:127.0.0.1:$RKW "$USER_NAME@127.0.0.1" 2> rkfwd.log & local fwd=$!
    for _ in $(seq 50); do grep -q forwarding rkfwd.log && break; sleep 0.1; done
    check "rekey ($1): -L forward, 4 MiB twice, intact" 0 "$RKSUM $RKSUM" \
        bash -c "for i in 1 2; do curl -s http://127.0.0.1:$RKL/rk.bin | sha256sum | cut -d' ' -f1; done | tr '\n' ' '"
    kill $fwd 2>/dev/null; wait $fwd 2>/dev/null
    check "rekey ($1): Pylon started rekeys in the forward" 0 "" rekeyed sshd.log 2
}
rekey_suite "$("$SSHD" -V 2>&1 | head -1 | cut -d, -f1)"
SYS_SSHD=/usr/sbin/sshd
if [ -x "$SYS_SSHD" ] && [ "$("$SYS_SSHD" -V 2>&1 | head -1)" != "$("$SSHD" -V 2>&1 | head -1)" ]; then
    MAIN_SSHD="$SSHD"; SSHD="$SYS_SSHD"
    rekey_suite "$("$SSHD" -V 2>&1 | head -1 | cut -d, -f1)"
    SSHD="$MAIN_SSHD"
else
    echo "skip rekey against the system sshd (none, or the same build)"
fi
kill $RKWEB 2>/dev/null; wait $RKWEB 2>/dev/null
start_sshd "HostKey $WORK/host_ed25519"

# --- post-quantum hybrid against OpenSSH itself (9.9 and later) ----------------
# OpenSSH 9.6 has no ML-KEM (the reference server below covers it then); the
# CI job "openssh10" runs this suite against OpenSSH 10 built from source.
if ssh -Q kex 2>/dev/null | grep -qx mlkem768x25519-sha256; then
    start_sshd "HostKey $WORK/host_ed25519" "KexAlgorithms mlkem768x25519-sha256"
    : > sshd.log   # sshd -E appends: only this connection's lines from here
    check "openssh: mlkem768x25519-sha256 only, login works" 0 "openssh-pq-ok" \
        "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo openssh-pq-ok"
    check "openssh: the server negotiated mlkem768x25519-sha256" 0 "" \
        grep -q "kex: algorithm: mlkem768x25519-sha256" sshd.log
    start_sshd "HostKey $WORK/host_ed25519"
    check "openssh: with the server's defaults, the hybrid is chosen" 0 "openssh-default-ok" \
        bash -c ": > sshd.log; '$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'echo openssh-default-ok' && grep -q 'kex: algorithm: mlkem768x25519-sha256' sshd.log"
    check "openssh: 4 MiB under the hybrid's keys"     0 "4194304" \
        bash -c "'$PYLON' -p $PORT '$USER_NAME@127.0.0.1' 'head -c 4194304 /dev/zero' | wc -c"
    start_sshd "HostKey $WORK/host_ed25519"
else
    echo "skip openssh: this sshd ($("$SSHD" -V 2>&1 | head -1)) has no mlkem768x25519-sha256"
fi

# --- interactive shell on a pty -----------------------------------------------
check "interactive shell: type, resize, paste, exit status" 0 "interactive ok" \
    python3 "$(dirname "$HOSTILE")/pty_drive.py" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1"
check "app mode: a session over framed pipes" 0 "app ok" \
    python3 "$(dirname "$HOSTILE")/app_drive.py" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1"
check "app mode: the agent reached through the app (Android's path)" 0 "agent through the app" \
    python3 "$(dirname "$HOSTILE")/app_drive.py" --bridge-agent "$PYLON" -p $PORT "$USER_NAME@127.0.0.1"
check "app mode: the emulator process (confined)" 0 "term process ok" \
    python3 "$(dirname "$HOSTILE")/term_proc.py" "$(dirname "$PYLON")/pylon-term"
FLUTTER="${FLUTTER:-$(command -v flutter || echo /home/user/tools/flutter/bin/flutter)}"
if [ -x "$FLUTTER" ] && [ -d "$(dirname "$HOSTILE")/../app" ]; then
    check "app: the Flutter app's process backend, end to end" 0 "All tests passed" \
        env PYLON_BIN_DIR="$(cd "$(dirname "$PYLON")" && pwd)" PYLON_TEST_TARGET="$USER_NAME@127.0.0.1" PYLON_TEST_PORT=$PORT \
        bash -c "cd '$(dirname "$HOSTILE")/../app' && '$FLUTTER' test test/process_backend_test.dart 2>&1"
else
    echo "skip app backend test (no flutter)"
fi
: > sshd.log
check "rekey: interactive shell while Pylon rekeys (packet limit)" 0 "interactive ok" \
    env PYLON_TEST_SSH_REKEY_PACKETS=25 python3 "$(dirname "$HOSTILE")/pty_drive.py" "$PYLON" -p $PORT "$USER_NAME@127.0.0.1"
check "rekey: Pylon started rekeys in the shell" 0 "" rekeyed sshd.log 2
check "interactive without a terminal is refused" 2 "needs a terminal" \
    bash -c "'$PYLON' -p $PORT '$USER_NAME@127.0.0.1' < /dev/null"

# --- keystroke timing on the wire (SPEC 5) -------------------------------------
# A recording proxy on another port, pinned with the same key.
TPORT=$((PORT + 2))
grep "^127.0.0.1:$PORT " "$PYLON_HOME/known_hosts" | sed "s/^127.0.0.1:$PORT /127.0.0.1:$TPORT /" >> "$PYLON_HOME/known_hosts"
TIMING="$(dirname "$HOSTILE")/timing_check.py"
check "keystrokes: fixed 20 ms ticks, one size, chaff" 0 "timing obfuscated" \
    python3 "$TIMING" $PORT $TPORT -- "$PYLON" -p {port} "$USER_NAME@127.0.0.1"
check "keystrokes: opting out shows plain timing" 0 "plain timing as expected" \
    python3 "$TIMING" --expect-plain $PORT $TPORT -- "$PYLON" --no-obfuscate-keystrokes -p {port} "$USER_NAME@127.0.0.1"

# --- local port forwarding ----------------------------------------------------
mkdir -p www && head -c 5242880 /dev/urandom > www/big.bin && echo forwarded-ok > www/small.txt
WPORT=$((PORT + 3)); LPORT=$((PORT + 4))
( cd www && exec python3 -m http.server $WPORT --bind 127.0.0.1 ) > /dev/null 2>&1 & WEB=$!
"$PYLON" -p $PORT -N -L $LPORT:127.0.0.1:$WPORT "$USER_NAME@127.0.0.1" 2> fwd.log & FWD=$!
for _ in $(seq 50); do grep -q forwarding fwd.log && break; sleep 0.1; done
check "forward: a small file through -L"       0 "forwarded-ok" \
    curl -s "http://127.0.0.1:$LPORT/small.txt"
check "forward: 5 MiB intact (flow control)"  0 "$(sha256sum www/big.bin | cut -d' ' -f1)" \
    bash -c "curl -s http://127.0.0.1:$LPORT/big.bin | sha256sum"
check "forward: four connections at once"      0 "4 of 4" \
    bash -c "for i in 1 2 3 4; do curl -s http://127.0.0.1:$LPORT/small.txt > c\$i.out & done; wait; echo \"\$(cat c?.out | grep -c forwarded-ok) of 4\""
kill $FWD 2>/dev/null; wait $FWD 2>/dev/null
# SOCKS5 (-D) and remote (-R) forwarding, against the same web server.
DPORT=$((PORT + 6)); RPORT=$((PORT + 7))
"$PYLON" -p $PORT -N -D $DPORT -R $RPORT:127.0.0.1:$WPORT "$USER_NAME@127.0.0.1" 2> fwd2.log & FWD=$!
for _ in $(seq 50); do grep -q "SOCKS5" fwd2.log && grep -q "from here" fwd2.log && break; sleep 0.1; done
check "socks: an IPv4 address through -D"      0 "forwarded-ok" \
    curl -s --socks5 "127.0.0.1:$DPORT" "http://127.0.0.1:$WPORT/small.txt"
check "socks: a host name, resolved by the server" 0 "forwarded-ok" \
    curl -s --socks5-hostname "127.0.0.1:$DPORT" "http://localhost:$WPORT/small.txt"
check "socks: 5 MiB intact"                    0 "$(sha256sum www/big.bin | cut -d' ' -f1)" \
    bash -c "curl -s --socks5 127.0.0.1:$DPORT http://127.0.0.1:$WPORT/big.bin | sha256sum"
check "socks: a name with odd bytes is refused" 97 "" \
    curl -s --socks5-hostname "127.0.0.1:$DPORT" "http://a_b.example:$WPORT/"
check "remote: the server's port reaches here" 0 "forwarded-ok" \
    curl -s "http://127.0.0.1:$RPORT/small.txt"
check "remote: the server bound loopback only" 0 "" \
    bash -c "P=\$(printf '%04X' $RPORT); grep -q \" 0100007F:\$P 00000000:0000 0A\" /proc/net/tcp && ! grep -q \" 00000000:\$P 00000000:0000 0A\" /proc/net/tcp"
kill $FWD $WEB 2>/dev/null; wait $FWD $WEB 2>/dev/null
check "remote: refuses a non-loopback bind"    2 "only loopback" \
    "$PYLON" -p $PORT -N -R 0.0.0.0:$RPORT:127.0.0.1:$WPORT "$USER_NAME@127.0.0.1"
check "forward: refuses a non-loopback bind"   2 "only loopback" \
    "$PYLON" -p $PORT -N -L 0.0.0.0:$LPORT:127.0.0.1:$WPORT "$USER_NAME@127.0.0.1"

# --- SFTP get / put -------------------------------------------------------------
head -c 3145728 /dev/urandom > up.bin; : > empty.bin
RDIR="$WORK/remote"; mkdir -p "$RDIR"
check "sftp: put 3 MiB"                        0 "3145728 bytes" \
    "$PYLON" put -p $PORT up.bin "$USER_NAME@127.0.0.1:$RDIR/up.bin"
check "sftp: the server has the same bytes"    0 "$(sha256sum up.bin | cut -d' ' -f1)" \
    sha256sum "$RDIR/up.bin"
check "sftp: get it back intact"               0 "$(sha256sum up.bin | cut -d' ' -f1)" \
    bash -c "'$PYLON' get -p $PORT '$USER_NAME@127.0.0.1:$RDIR/up.bin' down.bin 2>/dev/null && sha256sum down.bin"
check "sftp: refuses to replace a local file"  1 "not replaced" \
    "$PYLON" get -p $PORT "$USER_NAME@127.0.0.1:$RDIR/up.bin" down.bin
check "sftp: --force replaces it"              0 "3145728 bytes" \
    "$PYLON" get -p $PORT --force "$USER_NAME@127.0.0.1:$RDIR/up.bin" down.bin
ln -s "$WORK/elsewhere.bin" dangling.bin
check "sftp: a download never writes through a link" 1 "cannot write dangling.bin" \
    "$PYLON" get -p $PORT "$USER_NAME@127.0.0.1:$RDIR/up.bin" dangling.bin
check "sftp: ... and the link's target was not made" 1 "" test -e "$WORK/elsewhere.bin"
check "sftp: put refuses to replace a remote file" 1 "replaced only with --force" \
    "$PYLON" put -p $PORT up.bin "$USER_NAME@127.0.0.1:$RDIR/up.bin"
check "sftp: put --force replaces it"          0 "3145728 bytes" \
    "$PYLON" put -p $PORT --force up.bin "$USER_NAME@127.0.0.1:$RDIR/up.bin"
check "sftp: an empty file"                    0 "0 bytes" \
    "$PYLON" put -p $PORT empty.bin "$USER_NAME@127.0.0.1:$RDIR/empty.bin"
check "sftp: a missing remote file"            1 "cannot open" \
    "$PYLON" get -p $PORT "$USER_NAME@127.0.0.1:$RDIR/nope" nope.bin
check "sftp: escape bytes in a name are shown escaped" 1 'x1b.31mred on the server' \
    "$PYLON" get -p $PORT "$USER_NAME@127.0.0.1:$RDIR/$(printf '\033[31mred')" red.bin

# A 100 ms round trip: with requests in flight 8 MiB takes about a second
# each way; one request per round trip (32 KiB each) would take 26 s.
DPORT=$((PORT + 2)); head -c 8388608 /dev/urandom > far.bin
python3 "$(dirname "$HOSTILE")/delay_proxy.py" $DPORT $PORT 50 & echo $! > delay.pid
sleep 0.5; "$PYLON" pin -p $DPORT 127.0.0.1 "$(fp host_ed25519.pub)" > /dev/null
timed() { local s=$SECONDS; "$@" > /dev/null 2>&1 || return 1; echo "$((SECONDS - s)) s"; [ $((SECONDS - s)) -le 8 ]; }
check "sftp: put 8 MiB over a 100 ms round trip in seconds" 0 "" \
    timed "$PYLON" put -p $DPORT far.bin "$USER_NAME@127.0.0.1:$RDIR/far.bin"
check "sftp: get 8 MiB over a 100 ms round trip in seconds" 0 "" \
    timed "$PYLON" get -p $DPORT "$USER_NAME@127.0.0.1:$RDIR/far.bin" far_down.bin
check "sftp: the far file is intact both ways" 0 "" cmp far.bin far_down.bin
# A file that ends early while it is sent (here cut short part way; a
# read that fails part way looks the same once it leaves the handle open)
# is an error, never a shorter upload reported as complete.
short_put() {
    head -c 33554432 /dev/urandom > short.bin; rm -f "$RDIR/short.bin"
    # Cut once the upload is under way (the far end has its first bytes).
    ( for _ in $(seq 200); do
          [ "$(stat -c %s "$RDIR/short.bin" 2>/dev/null || echo 0)" -gt 0 ] && break; sleep 0.05
      done; truncate -s 1048576 short.bin ) &
    "$PYLON" put -p $DPORT --force short.bin "$USER_NAME@127.0.0.1:$RDIR/short.bin"
}
check "sftp: a local file that ends early fails the put" 1 "it ended after" short_put
kill "$(cat delay.pid)" 2>/dev/null

# --- pylon sftp: the interactive browser, and the app's framed requests --------
SD="$WORK/sftpdir"; mkdir -p "$SD/a/b"; echo hello > "$SD/a/f.txt"; echo x > "$SD/a/b/g"; ln -s f.txt "$SD/a/link"
echo "$(printf '\033')" > "$SD/a/$(printf '\033[31mred')"
sftp_run() { printf "$1" | "$PYLON" sftp -p $PORT "$USER_NAME@127.0.0.1:$SD" 2>&1; }
check "sftp shell: ls shows names escaped"       0 'x1b\[31mred' sftp_run 'cd a\nls\n'
check "sftp shell: a typed \\xHH name reaches it" 0 'moved .*/a/plain' sftp_run 'cd a\nmv \\x1b[31mred plain\n'
check "sftp shell: cp copies a file"              0 'copied .*/a/f2.txt' sftp_run 'cd a\ncp f.txt f2.txt\n'
check "sftp shell: cp refuses to replace"         0 'already exists; not replaced' sftp_run 'cd a\ncp f.txt f2.txt\n'
check "sftp shell: copy, paste beside: NAME copy" 0 'f copy.txt' sftp_run 'cd a\ncopy f.txt\npaste\n'
check "sftp shell: cut, paste moves"              0 'moved .*/a/f2.txt to .*/a/b/f2.txt' sftp_run 'cd a\ncut f2.txt\npaste b\n'
check "sftp shell: the cut file has moved"        0 '' test -f "$SD/a/b/f2.txt" -a ! -e "$SD/a/f2.txt"
check "sftp shell: cp -r copies a tree"           0 '2 files, 1 directories' sftp_run 'cd a\nmkdir c\ncp -r b c\n'
check "sftp shell: a copied tree is intact"       0 '' cmp "$SD/a/b/g" "$SD/a/c/b/g"
check "sftp shell: a symbolic link is not copied" 0 'symbolic link; not copied' sftp_run 'cd a\ncp link l2\n'
check "sftp shell: cut moves a link, not its target" 0 '' bash -c "printf 'cd a\ncut link\npaste c\n' | '$PYLON' sftp -p $PORT '$USER_NAME@127.0.0.1:$SD' >/dev/null 2>&1; test -L '$SD/a/c/link' -a -f '$SD/a/f.txt'"
check "sftp shell: no directory into itself"      0 'into itself' sftp_run 'cd a\ncp -r c c/sub\n'
check "sftp shell: mv refuses to replace"         0 'already exists; not replaced' sftp_run 'cd a\nmv f.txt f\\ copy.txt\n'
check "sftp shell: rm needs -r for a directory"   0 'rm -r' sftp_run 'cd a\nrm c\n'
check "sftp shell: rm -r removes a tree"          0 'removed 3 files and 2 directories' sftp_run 'cd a\nrm -r c\n'
check "sftp shell: rm -r leaves a link's target"  0 '' test -f "$SD/a/f.txt"
check "sftp shell: put and get"                   0 "6 bytes to $WORK/got.txt" sftp_run "cd a\nput $SD/a/f.txt up.txt\nget up.txt $WORK/got.txt\n"
check "sftp shell: get refuses to replace"        0 'not replaced (get -f' sftp_run "cd a\nget up.txt $WORK/got.txt\n"
check "sftp shell: put refuses to replace"        0 'not replaced (put -f' sftp_run "cd a\nput $SD/a/f.txt up.txt\n"
rm -rf "$SD"/*
python3 "$(dirname "$HOSTILE")/sftp_app_drive.py" "$PYLON" $PORT "$USER_NAME@127.0.0.1" "$SD" > app_sftp.out 2>&1
check "sftp app: framed requests, a clean exit"   0 'exit 0' cat app_sftp.out
check "sftp app: a file round trip is intact"     0 'get ok intact' cat app_sftp.out
check "sftp app: an upload never replaces"        0 'put again refused: .*already exists' cat app_sftp.out
check "sftp app: a move never replaces"           0 'move onto a file refused: .*already exists' cat app_sftp.out
check "sftp app: no directory into itself"        0 'copy into itself refused' cat app_sftp.out
check "sftp app: a free name for a copy"          0 'free name up copy.bin' cat app_sftp.out
check "sftp app: the tree after it all"           0 'list moved.bin new' cat app_sftp.out
check "sftp app: 24 MB of uploads in one session, memory flat" 0 "" \
    awk '/^peak MB/ { exit !($3 < 128) }' app_sftp.out

# --- ProxyJump ------------------------------------------------------------------
# A second sshd is the target, with its own host key; the first is the jump.
JT=$((PORT + 5))
sed -e "s/^Port .*/Port $JT/" -e "s#^PidFile .*#PidFile $WORK/target.pid#" -e "/^HostKey/d" sshd_config > target_config
echo "HostKey $WORK/host_ecdsa" >> target_config
"$SSHD" -f target_config -E "$WORK/target.log"; sleep 0.5
check "jump: an unpinned target is refused"     1 "does not trust a key on first use" \
    "$PYLON" -J "$USER_NAME@127.0.0.1:$PORT" -p $JT "$USER_NAME@127.0.0.1" true
check "jump: pin the target through the jump"   0 "pinned" \
    "$PYLON" pin -J "$USER_NAME@127.0.0.1:$PORT" -p $JT 127.0.0.1 "$(fp host_ecdsa.pub)"
check "jump: run a command on the target"       0 "via-jump" \
    "$PYLON" -J "$USER_NAME@127.0.0.1:$PORT" -p $JT "$USER_NAME@127.0.0.1" "echo via-jump"
check "jump: the target saw the jump host"      0 "" \
    grep -q "Connection from 127.0.0.1" "$WORK/target.log"
check "jump: the jump host relayed (direct-tcpip)" 0 "" \
    grep -q "direct-tcpip" sshd.log
check "jump: SFTP through the jump"             0 "3145728 bytes" \
    "$PYLON" get -J "$USER_NAME@127.0.0.1:$PORT" -p $JT "$USER_NAME@127.0.0.1:$RDIR/up.bin" viajump.bin
: > sshd.log; : > target.log
check "jump: SFTP through the jump while both connections rekey" 0 "$(sha256sum up.bin | cut -d' ' -f1)" \
    bash -c "PYLON_TEST_SSH_REKEY_BYTES=262144 '$PYLON' get -J '$USER_NAME@127.0.0.1:$PORT' -p $JT '$USER_NAME@127.0.0.1:$RDIR/up.bin' viajump_rk.bin >/dev/null 2>&1; sha256sum viajump_rk.bin"
check "jump: Pylon rekeyed the jump connection" 0 "" rekeyed sshd.log 2
check "jump: Pylon rekeyed the target connection" 0 "" rekeyed target.log 2
check "jump: nothing listening behind the jump" 1 "pylon:" \
    "$PYLON" -J "$USER_NAME@127.0.0.1:$PORT" -p 1 "$USER_NAME@127.0.0.1" true
kill "$(cat "$WORK/target.pid")" 2>/dev/null

# --- the Pylon protocol (EXPERIMENTAL): pylond, UDP, roaming --------------------
PYLOND="$(dirname "$PYLON")/pylond"
RELTOOL="$(dirname "$PYLON")/pylon-release"
if [ -x "$PYLOND" ]; then
    # Release integrity (SPEC 8.2): pylond goes out as a release signed by
    # 2 of 3 test release keys and logged under a head signed by a test log
    # key, made here with pylon-release; pylon trusts those keys only
    # through --pylond-roots (this build pins no release keys yet).
    PYF="--pylond-unverified --pylond $PYLOND"
    if [ -x "$RELTOOL" ]; then
        mkdir -p rk rel log
        for k in r1 r2 r3 l1 x1; do "$RELTOOL" keygen rk/$k > /dev/null; done
        "$RELTOOL" roots roots 2 rk/r1.pub rk/r2.pub rk/r3.pub --log 1 rk/l1.pub > /dev/null
        # Release a (0.1.0, counter 1), then b (0.2.0, counter 2): a log of two.
        newrel() {   # DIR VERSION COUNTER KEYS...
            local d=$1 v=$2 n=$3; shift 3
            mkdir -p "$d" && cp "$PYLOND" "$d/pylond-x86_64"
            "$RELTOOL" manifest "$v" "$n" "$d" "$d/pylond.release" > /dev/null
            for k in "$@"; do "$RELTOOL" sign "$d/pylond.release" rk/$k.key > /dev/null; done
        }
        logrel() {   # LOG DIR...: append each, sign the head, write each proof
            local l=$1 d; shift
            for d in "$@"; do "$RELTOOL" log-append "$l" "$d/pylond.release" > /dev/null; done
            "$RELTOOL" sign "$l/head" rk/l1.key > /dev/null
            for d in "$@"; do "$RELTOOL" proof "$l" "$d/pylond.release" "$d/pylond.proof" > /dev/null; done
        }
        newrel rel 0.1.0 1 r1 r2
        newrel relb 0.2.0 2 r2 r3
        logrel log rel relb
        PYF="--pylond-roots $WORK/roots --pylond $WORK/rel"
        check "release: pylon-release verifies the test release" 0 "signed by 2, entry 0 of 2" \
            "$RELTOOL" verify roots rel
        check "release: pylon pylond-check accepts it" 0 "pylond-x86_64 0.1.0 (release 1): signed by 2 release keys, entry 0 of the log's 2" \
            "$PYLON" pylond-check --pylond-roots roots rel
        check "release: a release signed by other keys is refused under the pinned keys" 1 "refusing to push pylond: the release is signed by 0 of the 2 release keys it needs" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond rel "$USER_NAME@127.0.0.1"
        # A tampered pylond: one byte more than the release names.
        cp -r rel relt && printf 'x' >> relt/pylond-x86_64
        TH=$(sha256sum relt/pylond-x86_64 | cut -d' ' -f1)
        check "release: a tampered pylond is refused before it is pushed" 1 "refusing to push pylond: this pylond (sha256 $TH) is not the x86_64 build in release 0.1.0's manifest" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond relt "$USER_NAME@127.0.0.1"
        check "release: the tampered pylond never reached the host" 0 "absent" \
            bash -c "test -e \$HOME/.cache/pylon/pylond-$TH && echo present || echo absent"
        # Its manifest edited to name the tampered build: the signatures fail.
        sed -i "s/^pylond x86_64 [0-9a-f]*/pylond x86_64 $TH/" relt/pylond.release
        check "release: an edited manifest loses its signatures" 1 "signed by 0 of the 2 release keys" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond relt "$USER_NAME@127.0.0.1"
        # Signed by one key of the two needed, logged.
        newrel rel1 0.1.1 3 r1; logrel log1 rel1
        check "release: one signature of the two needed is refused" 1 "signed by 1 of the 2 release keys it needs" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond rel1 "$USER_NAME@127.0.0.1"
        # Signed by an unpinned key with a pinned one.
        newrel relx 0.1.1 3 r1 x1; logrel logx relx
        check "release: an unpinned signer does not count" 1 "signed by 1 of the 2 release keys it needs" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond relx "$USER_NAME@127.0.0.1"
        # Signed but not logged: the proof is another release's.
        newrel relu 0.3.0 4 r1 r2; cp relb/pylond.proof relu/
        check "release: an unlogged release is refused" 1 "the release is not in the log" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond relu "$USER_NAME@127.0.0.1"
        # Its tree head signed by a release key instead of the log key.
        newrel rels 0.3.0 4 r1 r2; "$RELTOOL" log-append logs rels/pylond.release > /dev/null
        "$RELTOOL" sign logs/head rk/r1.key > /dev/null; "$RELTOOL" proof logs rels/pylond.release rels/pylond.proof > /dev/null
        check "release: a tree head without the log key is refused" 1 "tree head is signed by 0 of the 1 log keys" \
            "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond rels "$USER_NAME@127.0.0.1"
        # Rollback and forks, in a home of their own: release b (counter 2)
        # pushed, then a (counter 1) is refused; a log forked at the same
        # size is refused.
        mkdir -p rbhome && cp "$PYLON_HOME/known_hosts" rbhome/
        check "release: pylond-check records release 2" 0 "0.2.0 (release 2)" \
            env PYLON_HOME="$WORK/rbhome" "$PYLON" pylond-check --pylond-roots roots relb
        check "release: a rollback to release 1 is refused" 1 "rollback: release 0.1.0 (counter 1) is older than release 0.2.0 (counter 2), accepted before" \
            env PYLON_HOME="$WORK/rbhome" "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond rel "$USER_NAME@127.0.0.1"
        newrel relf 0.2.0 2 r1 r3; cp rel/pylond.release relf0.release
        mkdir -p logf && "$RELTOOL" log-append logf relf0.release > /dev/null
        "$RELTOOL" log-append logf relf/pylond.release > /dev/null; "$RELTOOL" sign logf/head rk/l1.key > /dev/null
        "$RELTOOL" proof logf relf/pylond.release relf/pylond.proof > /dev/null
        check "release: a forked log (another head of the same size) is refused" 1 "differs from the one seen before: the log was forked or rewritten" \
            env PYLON_HOME="$WORK/rbhome" "$PYLON" -p $PORT -N -L $((PORT + 16)):127.0.0.1:1 --pylond-roots roots --pylond relf "$USER_NAME@127.0.0.1"
        # The developer escape hatch says what it skips.
        check "release: --pylond-unverified pushes, with a warning" 0 "WARNING: pushing an unverified pylond" \
            bash -c "mkdir -p \$HOME/pylon-interop-$PORT && echo unverified > unv.txt && '$PYLON' put -p $PORT --pylond-unverified --pylond '$PYLOND' unv.txt '$USER_NAME@127.0.0.1:pylon-interop-$PORT/unv.txt'"
    else
        echo "note: no $RELTOOL; the Pylon protocol cases run with --pylond-unverified"
    fi
    mkdir -p www2 && echo pylon-proto-ok > www2/small.txt && head -c 3000000 /dev/urandom > www2/big.bin
    W2=$((PORT + 9)); L2=$((PORT + 10)); L3=$((PORT + 11))
    ( cd www2 && exec python3 -m http.server $W2 --bind 127.0.0.1 ) > /dev/null 2>&1 & WEB2=$!
    "$PYLON" -p $PORT -N -L $L2:127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pp.log & PP=$!
    for _ in $(seq 100); do grep -q "forwarding" pp.log && break; sleep 0.2; done
    PPORT=$(sed -n 's/.*session to 127.0.0.1:\([0-9]*\).*/\1/p' pp.log)
    check "pylon protocol: SSH closed after the bootstrap" 0 "SSH closed" cat pp.log
check "pylond: its run directory is the user's runtime directory when there is one" 0 "" \
    bash -c "x=\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}; ! [ -O \"\$x\" ] || [ -d \"\$x/pylon-\$(id -u)\" ]"
    check "pylon protocol: a file through -L"      0 "pylon-proto-ok" \
        curl -s -m 10 "http://127.0.0.1:$L2/small.txt"
    check "pylon protocol: 3 MB intact (reliable streams)" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "curl -s -m 60 http://127.0.0.1:$L2/big.bin | sha256sum"
    check "pylond: stored by hash, 0500 in a 0700 directory" 0 "500 700" \
        bash -c "stat -c %a \$HOME/.cache/pylon/pylond-* | head -1 | tr '\\n' ' '; stat -c %a \$HOME/.cache/pylon"
    # An independent client written from SPEC 9.7 (tests/pylon_ref.py, on
    # pyca/cryptography) speaks the protocol pylond speaks.
    RR=$(mktemp -d /tmp/pyr.XXXXXX); RH=$(mktemp -d /tmp/pyh.XXXXXX)
    check "pylon protocol: an independent client from the SPEC interoperates" 0 "reference client: ok" \
        python3 "$(dirname "$HOSTILE")/pylon_ref.py" "$PYLOND" "$RR/run" "$RH"
    rm -rf "$RR" "$RH"
    check "pylond: silent to an unauthenticated datagram" 0 "no reply" \
        python3 -c "
import socket, os
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(1.5)
s.sendto(bytes([1, 0, 0, 0]) + os.urandom(1280), ('127.0.0.1', $PPORT))
s.sendto(os.urandom(64), ('127.0.0.1', $PPORT))
try:
    s.recvfrom(4096); print('replied')
except socket.timeout:
    print('no reply')"
    kill $PP 2>/dev/null; wait $PP 2>/dev/null
    # A session daemon serves only clients that pushed its own build with
    # the same choices: another build (here an unverified one) gets a
    # daemon of its own, never the running one.
    cp "$PYLOND" pylond-other && printf 'other build' >> pylond-other
    HB=$(sha256sum pylond-other | cut -d' ' -f1)
    mkdir -p "$HOME/pylon-interop-$PORT"
    check "pylond: another build is not served by the running daemon" 0 "" \
        bash -c "'$PYLON' put -p $PORT --pylond-unverified --pylond pylond-other www2/small.txt '$USER_NAME@127.0.0.1:pylon-interop-$PORT/other.txt' > /dev/null 2>&1 && pgrep -f '^[^ ]*pylond-$HB serve' > /dev/null"
    pkill -f "^[^ ]*pylond-$HB serve" 2>/dev/null
    # Names and IPv6: the link goes to the address the SSH connection reached.
    HD6="pylon-interop6-$PORT"; mkdir -p "$HOME/$HD6"
    "$PYLON" pin -p $PORT localhost "$(fp host_ed25519.pub)" > /dev/null
    check "pylon protocol: by host name, to the address SSH reached" 0 "session to 127.0.0.1:" \
        "$PYLON" put -p $PORT $PYF www2/small.txt "$USER_NAME@localhost:$HD6/byname.txt"
    if [ "$HAVE6" = 1 ]; then
        # pylond runs one session daemon per server address: the one for
        # ::1 is stopped after these cases, so later counts see one.
        D_BEFORE="$(pgrep -f '^[^ ]*pylond-[0-9a-f]+ serve' | sort)"
        "$PYLON" pin -p $PORT ::1 "$(fp host_ed25519.pub)" > /dev/null
        check "pylon protocol: over IPv6 (::1)"     0 "session to \[::1\]:" \
            "$PYLON" put -p $PORT $PYF www2/small.txt "$USER_NAME@[::1]:$HD6/v6.txt"
        check "pylon protocol: over IPv6, the file arrived" 0 "pylon-proto-ok" cat "$HOME/$HD6/v6.txt"
        "$PYLON" -p $PORT -N -L $L2:127.0.0.1:$W2 $PYF "$USER_NAME@::1" 2> p6.log & P6=$!
        for _ in $(seq 100); do grep -q "forwarding" p6.log && break; sleep 0.2; done
        check "pylon protocol: -L over IPv6, 3 MB intact" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
            bash -c "curl -s -m 60 http://127.0.0.1:$L2/big.bin | sha256sum"
        check "pylon protocol: pylond bound UDP on ::1" 0 "" \
            bash -c "grep -q ' 00000000000000000000000001000000:' /proc/net/udp6"
        kill $P6 2>/dev/null; wait $P6 2>/dev/null
        comm -13 <(echo "$D_BEFORE") <(pgrep -f '^[^ ]*pylond-[0-9a-f]+ serve' | sort) | xargs -r kill 2>/dev/null
    else
        echo "note: no IPv6 loopback; the IPv6 cases are skipped"
    fi
    rm -rf "$HOME/$HD6"
    # SOCKS5 (-D) over the Pylon protocol: the handshake runs in the client,
    # pylond connects (and resolves names).
    DP=$((PORT + 13))
    "$PYLON" -p $PORT -N -D $DP $PYF "$USER_NAME@127.0.0.1" 2> pd.log & PD=$!
    for _ in $(seq 100); do grep -q "SOCKS5" pd.log && break; sleep 0.2; done
    check "pylon protocol: SOCKS5 (-D), a host name resolved by pylond" 0 "pylon-proto-ok" \
        curl -s -m 10 --socks5-hostname "127.0.0.1:$DP" "http://localhost:$W2/small.txt"
    check "pylon protocol: SOCKS5 (-D), 3 MB intact" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "curl -s -m 60 --socks5 127.0.0.1:$DP http://127.0.0.1:$W2/big.bin | sha256sum"
    # curl reports the refusal as 7 (couldn't connect) or, from 8.x, 97
    # (proxy handshake error): either is the SOCKS reply 5 reaching it.
    check "pylon protocol: SOCKS5 (-D), a closed port is refused (reply 5)" 0 "" \
        bash -c "curl -s -m 10 --socks5 127.0.0.1:$DP http://127.0.0.1:1/; r=\$?; echo curl exit \$r; [ \$r = 7 ] || [ \$r = 97 ]"
    check "pylon protocol: SOCKS5 (-D), a name with odd bytes is refused" 97 "" \
        curl -s -m 10 --socks5-hostname "127.0.0.1:$DP" "http://a_b.example:$W2/"
    kill $PD 2>/dev/null; wait $PD 2>/dev/null
    # Remote forwarding (-R) over the Pylon protocol: pylond (confined)
    # listens on its loopback, the client connects here.
    RP=$((PORT + 14))
    "$PYLON" -p $PORT -N -R $RP:127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pR.log & PRR=$!
    for _ in $(seq 100); do grep -q "from here" pR.log && break; sleep 0.2; done
    check "pylon protocol: -R, the server's port reaches here" 0 "pylon-proto-ok" \
        curl -s -m 10 "http://127.0.0.1:$RP/small.txt"
    check "pylon protocol: -R, 3 MB intact" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "curl -s -m 60 http://127.0.0.1:$RP/big.bin | sha256sum"
    check "pylon protocol: -R, pylond bound loopback only" 0 "" \
        bash -c "P=\$(printf '%04X' $RP); grep -q \" 0100007F:\$P 00000000:0000 0A\" /proc/net/tcp && ! grep -q \" 00000000:\$P 00000000:0000 0A\" /proc/net/tcp"
    check "pylon protocol: -R, the port is held by the confined daemon" 0 "Seccomp:	2" listener_seccomp $RP
    kill $PRR 2>/dev/null; wait $PRR 2>/dev/null
    "$PYLON" -p $PORT -N -R $RP:127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pR2.log & PRR=$!
    for _ in $(seq 100); do grep -q "from here" pR2.log && break; sleep 0.2; done
    check "pylon protocol: -R, a new client takes the port over" 0 "pylon-proto-ok" \
        curl -s -m 10 "http://127.0.0.1:$RP/small.txt"
    kill $PRR 2>/dev/null; wait $PRR 2>/dev/null
    # Files over the Pylon protocol: resumable get and put (pylond's file
    # helper works only beneath \$HOME, so the remote side lives there).
    HD="pylon-interop-$PORT"; mkdir -p "$HOME/$HD"; head -c 3000000 /dev/urandom > pf.bin
    PFSUM="$(sha256sum pf.bin | cut -d' ' -f1)"
    check "pylon protocol: put 3 MB (a path under \$HOME)" 0 "3000000 bytes" \
        "$PYLON" put -p $PORT $PYF pf.bin "$USER_NAME@127.0.0.1:$HD/pf.bin"
    check "pylon protocol: pylond wrote the same bytes" 0 "$PFSUM" sha256sum "$HOME/$HD/pf.bin"
    check "pylon protocol: get it back intact" 0 "$PFSUM" \
        bash -c "'$PYLON' get -p $PORT $PYF '$USER_NAME@127.0.0.1:$HD/pf.bin' pg.bin 2>/dev/null && sha256sum pg.bin"
    check "pylon protocol: get refuses to replace a local file" 1 "or --resume to continue it" \
        "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:$HD/pf.bin" pg.bin
    # The file helper reaches a file only without a symbolic link on the
    # way: a link in \$HOME cannot lead it to a hidden file or out of \$HOME.
    mkdir -p "$HOME/$HD/hid"; echo secret > "$HOME/$HD/hid/.k"; ln -sfn "$HOME/$HD/hid/.k" "$HOME/$HD/lnk"; ln -sfn "$HOME/$HD/hid" "$HOME/$HD/dl"
    check "pylon protocol: get refuses a symbolic link" 1 "reached without a symbolic link" \
        "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:$HD/lnk" pl.bin
    check "pylon protocol: put refuses a link on the way" 1 "reached without a symbolic link" \
        "$PYLON" put -p $PORT $PYF pf.bin "$USER_NAME@127.0.0.1:$HD/dl/new.bin"
    check "pylon protocol: nothing written through the links" 0 "secret" \
        bash -c "cat '$HOME/$HD/hid/.k'; test ! -e '$HOME/$HD/hid/new.bin'"
    check "pylon protocol: an interrupted get" 1 "stopped" \
        env PYLON_TEST_STOP_AFTER=1000000 "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:$HD/pf.bin" pi.bin
    check "pylon protocol: get --resume continues where it stopped" 0 "resumed at 983040" \
        "$PYLON" get -p $PORT $PYF --resume "$USER_NAME@127.0.0.1:$HD/pf.bin" pi.bin
    check "pylon protocol: the resumed get is intact" 0 "$PFSUM" sha256sum pi.bin
    check "pylon protocol: an interrupted put" 1 "stopped" \
        env PYLON_TEST_STOP_AFTER=1000000 "$PYLON" put -p $PORT $PYF pf.bin "$USER_NAME@127.0.0.1:$HD/pp.bin"
    check "pylon protocol: put --resume continues where it stopped" 0 "resumed at" \
        "$PYLON" put -p $PORT $PYF --resume pf.bin "$USER_NAME@127.0.0.1:$HD/pp.bin"
    check "pylon protocol: the resumed put is intact" 0 "$PFSUM" sha256sum "$HOME/$HD/pp.bin"
    check "pylon protocol: a missing remote file" 1 "no such file" \
        "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:$HD/nope" nope.bin
    check "pylon protocol: a remote name with escape bytes is refused" 2 "printable ASCII" \
        "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:$HD/$(printf '\033[31mred')" red2.bin
    check "pylon protocol: a put outside \$HOME is refused (Landlock)" 1 "cannot write the file" \
        "$PYLON" put -p $PORT $PYF pf.bin "$USER_NAME@127.0.0.1:$WORK/outside.bin"
    # SPEC 8.4: the daemon touches no file; its file helper stays beneath
    # \$HOME and away from hidden names (~/.ssh, ~/.bashrc, ...), whatever
    # the daemon asks of it.
    check "pylon protocol: a put to a hidden name is refused" 1 "does not touch hidden files" \
        "$PYLON" put -p $PORT $PYF www2/small.txt "$USER_NAME@127.0.0.1:$HD/.hidden.txt"
    check "pylon protocol: the hidden file was not made" 0 "absent" \
        bash -c "test -e \$HOME/$HD/.hidden.txt && echo present || echo absent"
    check "pylon protocol: ~/.ssh is out of the file helper's reach" 1 "cannot read the file: pylond does not touch hidden" \
        "$PYLON" get -p $PORT $PYF "$USER_NAME@127.0.0.1:.ssh/authorized_keys" ak.bin
    check "pylon protocol: a path with .. is refused" 1 "has a . or .. in it" \
        "$PYLON" put -p $PORT $PYF www2/small.txt "$USER_NAME@127.0.0.1:$HD/../$HD/dd.txt"
    echo original > "$HOME/$HD/probe"
    check "pylond: the daemon's confinement leaves it no file to read, write or make" 0 "read refused, append refused, create refused, /etc allowed" \
        "$PYLOND" check-confinement "$HOME/$HD/probe"
    check "pylond: the probe file is untouched" 0 "original" \
        bash -c "cat \$HOME/$HD/probe; test ! -e \$HOME/$HD/probe.new"
    rm -rf "$HOME/$HD"
    # Roaming: the client moves to a new UDP socket mid-transfer.
    PYLON_TEST_REBIND_AFTER=300 "$PYLON" -p $PORT -N -L $L3:127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pr.log & PR=$!
    for _ in $(seq 100); do grep -q "forwarding" pr.log && break; sleep 0.2; done
    check "pylon protocol: roaming mid-transfer, 3 MB intact" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "curl -s -m 60 http://127.0.0.1:$L3/big.bin | sha256sum"
    check "pylon protocol: the client did change sockets" 0 "moved to a new UDP socket" cat pr.log
    # Rekeying every second during a transfer (the test hook; 2 minutes otherwise).
    PYLON_TEST_REKEY_SECS=1 "$PYLON" -p $PORT -N -L $((PORT + 12)):127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pk.log & PK=$!
    for _ in $(seq 100); do grep -q "forwarding" pk.log && break; sleep 0.2; done
    check "pylon protocol: rekeying mid-transfer, 3 MB intact" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "sleep 2.5; curl -s -m 60 --limit-rate 600k http://127.0.0.1:$((PORT + 12))/big.bin | sha256sum"
    check "pylon protocol: the keys did change" 0 "" bash -c "test \$(grep -c 'new session keys' pk.log) -ge 3"
    kill $PK 2>/dev/null; wait $PK 2>/dev/null
    # SPEC 9.7: a bootstrap that reaches a pylond whose host does not have
    # the SSH host key the client verified (a server relaying it to
    # another) is refused, and nothing is served.
    check "pylon protocol: a bootstrap for another host's key is refused" 1 "the SSH host key the client verified is not one of this host's" \
        env PYLON_TEST_HOST_KEYS="$WORK/host_other.pub" "$PYLON" -p $PORT -N -L $((PORT + 17)):127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1"
    # SPEC 10.4 (REVIEW PR-1): a connection ends at its lifetime (12 hours;
    # 4 s under the test hook), pylond saying so.
    check "pylon protocol: a connection ends at its lifetime, and says so" 1 "pylond ended this connection" \
        env PYLON_TEST_LIFETIME_SECS=4 timeout 30 "$PYLON" -p $PORT -N -L $((PORT + 18)):127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1"
    # Those two ran daemons of their own (the host keys and the lifetime are
    # part of a daemon's identity): stop them, so one daemon is left.
    pkill -f "pylond-.* serve.*(host_other\.pub|--lifetime 4)" 2>/dev/null; sleep 0.5
    kill $PR $WEB2 2>/dev/null; wait $PR $WEB2 2>/dev/null
    check "pylon protocol: a terminal (type, resize, paste, exit status)" 0 "interactive ok" \
        python3 "$(dirname "$HOSTILE")/pty_drive.py" "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1"
    check "pylon protocol: a terminal that roams mid-session" 0 "interactive ok" \
        env PYLON_TEST_REBIND_AFTER=60 python3 "$(dirname "$HOSTILE")/pty_drive.py" "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1"
    check "pylon protocol: re-attach from a new client (screen and shell kept)" 0 "reattach ok" \
        python3 "$(dirname "$HOSTILE")/attach_drive.py" "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1"
    # One daemon for every client: the confined daemon, its terminal
    # broker, and the original process waiting on the daemon.
    check "pylon protocol: one session daemon serves every client" 0 "3" \
        bash -c "pgrep -fc 'pylond-.* serve'"
    check "pylond: confined (seccomp filter, no new privileges)" 0 "NoNewPrivs:	1 Seccomp:	2" \
        bash -c "for p in \$(pgrep -f 'pylond-[0-9a-f]* serve'); do grep -hE '^(NoNewPrivs|Seccomp):' /proc/\$p/status | tr '\\n' ' '; echo; done; true"
    check "pylond: its file helper is confined too" 0 "NoNewPrivs:	1 Seccomp:	2" \
        bash -c "for p in \$(pgrep -f '^/proc/self/exe xfer '); do grep -hE '^(NoNewPrivs|Seccomp):' /proc/\$p/status | tr '\\n' ' '; echo; done; true"
    check "pylon protocol: app mode over the Pylon protocol" 0 "app ok" \
        python3 "$(dirname "$HOSTILE")/app_drive.py" "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1"
    # SPEC 9.8: a silent link is reported (reconnecting, back, gone) and
    # the shell picked up again with --session.
    check "pylon protocol: a quiet link is reported, and the shell picked up again" 0 "link watch ok" \
        env PYLOND_HASH="$(sha256sum "$PYLOND" | cut -d' ' -f1)" python3 "$(dirname "$HOSTILE")/link_watch_drive.py" "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1"
    check "pylon protocol: --pylond with a COMMAND is refused" 2 "not a COMMAND" \
        "$PYLON" -p $PORT $PYF "$USER_NAME@127.0.0.1" true
    # Under load pylond answers an init with a cookie and does no
    # asymmetric work until the init comes back with mac2 (a fresh daemon
    # started with the test hook that keeps it always under load).
    pkill -f "pylond-.* serve" 2>/dev/null; sleep 0.5
    ( cd www2 && exec python3 -m http.server $W2 --bind 127.0.0.1 ) > /dev/null 2>&1 & WEB2=$!
    PYLON_TEST_BUSY=1 PYLON_TEST_REKEY_SECS=1 "$PYLON" -p $PORT -N -L $((PORT + 15)):127.0.0.1:$W2 $PYF "$USER_NAME@127.0.0.1" 2> pc.log & PC=$!
    for _ in $(seq 100); do grep -q "forwarding" pc.log && break; sleep 0.2; done
    check "pylon protocol: under load, the handshake takes a cookie (mac2)" 0 "sent a cookie; retrying with mac2" cat pc.log
    check "pylon protocol: under load, 3 MB intact while rekeying" 0 "$(sha256sum www2/big.bin | cut -d' ' -f1)" \
        bash -c "sleep 2.5; curl -s -m 60 --limit-rate 600k http://127.0.0.1:$((PORT + 15))/big.bin | sha256sum"
    check "pylon protocol: under load, rekeying with mac2" 0 "" bash -c "test \$(grep -c 'new session keys' pc.log) -ge 3"
    check "pylond: under load, still silent without mac1" 0 "no reply" \
        python3 -c "
import socket, os
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(1.5)
s.sendto(bytes([1, 0, 0, 0]) + os.urandom(1280), ('127.0.0.1', $(sed -n 's/.*session to 127.0.0.1:\([0-9]*\).*/\1/p' pc.log)))
try:
    s.recvfrom(4096); print('replied')
except socket.timeout:
    print('no reply')"
    check "pylon protocol: data packets padded to 64 bytes" 0 "padded" \
        python3 "$(dirname "$HOSTILE")/pad_check.py" "$(sed -n 's/.*session to 127.0.0.1:\([0-9]*\).*/\1/p' pc.log)" -- curl -s -m 10 "http://127.0.0.1:$((PORT + 15))/small.txt"
    kill $PC $WEB2 2>/dev/null; wait $PC $WEB2 2>/dev/null
    pkill -f "pylond-.* serve" 2>/dev/null
else
    echo "skip pylon protocol (no $PYLOND)"
fi

# --- an agent with no acceptable key -----------------------------------------
ssh-add -q -D; ssh-keygen -q -t ed25519 -N '' -f stranger; ssh-add -q stranger
check "unknown user key fails cleanly"         1 "accepted none" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true

# --- post-quantum hybrid (mlkem768x25519-sha256) ------------------------------
# OpenSSH 9.6 here has no ML-KEM, so a reference server built on OpenSSL's
# primitives (pq_server.py) checks the hybrid exchange end to end.
# The reference server needs ML-KEM in Python's cryptography (45 or later);
# where it is older (Ubuntu's package), the OpenSSH cases above, when the
# sshd has ML-KEM, are the hybrid's check.
if python3 -c "from cryptography.hazmat.primitives.asymmetric import mlkem" 2>/dev/null; then
PQPORT=$((PORT + 8)); PQSEED=0708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20212223242526
PQFP=$(python3 -c "
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
import hashlib, base64, struct
pk = ed25519.Ed25519PrivateKey.from_private_bytes(bytes.fromhex('$PQSEED')).public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
b = struct.pack('>I', 11) + b'ssh-ed25519' + struct.pack('>I', 32) + pk
print('SHA256:' + base64.b64encode(hashlib.sha256(b).digest()).decode().rstrip('='))")
python3 "$(dirname "$HOSTILE")/pq_server.py" $PQPORT $PQSEED ok > pq.log 2>&1 & PQ=$!
sleep 0.5
check "pq: pin verifies the hybrid exchange's signature" 0 "pinned" \
    "$PYLON" pin -p $PQPORT 127.0.0.1 "$PQFP"
check "pq: keys agree in both directions"      1 "post-quantum handshake verified" \
    "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1" true
check "pq: the server decrypted our packet"    0 "SERVER-DECRYPTED type 5: ssh-userauth" \
    cat pq.log
kill $PQ 2>/dev/null; wait $PQ 2>/dev/null
python3 "$(dirname "$HOSTILE")/pq_server.py" $PQPORT $PQSEED bad-ct > pq2.log 2>&1 & PQ=$!
sleep 0.5
check "pq: a corrupted ML-KEM ciphertext fails the signature" 1 "does not verify" \
    "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1" true
kill $PQ 2>/dev/null; wait $PQ 2>/dev/null
# A server without strict kex (no Terrapin fix) that completes the exchange:
# --allow-no-strict lets the named host through, with a warning, and never
# a jump host.
python3 "$(dirname "$HOSTILE")/pq_server.py" $PQPORT $PQSEED no-strict > pq3.log 2>&1 & PQ=$!
sleep 0.5
check "no-strict: refused without the exception" 1 "does not support strict key exchange" \
    "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1" true
check "no-strict: --allow-no-strict proceeds, with the warning" 0 "2" \
    bash -c "'$PYLON' --allow-no-strict -p $PQPORT '$USER_NAME@127.0.0.1' true 2>&1 | grep -c -e 'WARNING: 127.0.0.1 does not support strict key exchange' -e 'post-quantum handshake verified'"
check "no-strict: the warning names Terrapin-style truncation" 1 "prefix truncation" \
    "$PYLON" --allow-no-strict -p $PQPORT "$USER_NAME@127.0.0.1" true
check "no-strict: the session keys worked"     0 "SERVER-DECRYPTED type 5: ssh-userauth" \
    cat pq3.log
NS0=$(grep -c SERVER-DECRYPTED pq3.log)
check "no-strict: a jump host is refused even with --allow-no-strict" 1 "never to a jump host" \
    "$PYLON" --allow-no-strict -J "$USER_NAME@127.0.0.1:$PQPORT" -p $PORT "$USER_NAME@127.0.0.1" true
check "no-strict: the jump host got no keyed packet" 0 "" \
    bash -c "test \$(grep -c SERVER-DECRYPTED pq3.log) -eq $NS0"
kill $PQ 2>/dev/null; wait $PQ 2>/dev/null
# A pinned host that turns hostile after the handshake (evil_server.py,
# same host key): what it sends must never pass for Pylon's own output.
EVIL="$(dirname "$HOSTILE")/evil_server.py"
FRAMES="$(dirname "$HOSTILE")/frames_check.py"
EV=""
evil() { [ -n "$EV" ] && { kill $EV 2>/dev/null; wait $EV 2>/dev/null; }; python3 "$EVIL" $PQPORT $PQSEED "$1" > evil.log 2>&1 & EV=$!; sleep 0.5; }
evil data-before-reply
check "hostile host: data before a reply is not written as app frames" 0 "^frames: 4,1$" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
check "hostile host: data before a reply reaches the terminal as its output" 0 "EVIL-BEFORE-REPLY" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
check "hostile host: --app takes no COMMAND" 2 "not a COMMAND" \
    "$PYLON" --app -p $PQPORT "$USER_NAME@127.0.0.1" true
evil banner-refusal
check "hostile host: every banner line is marked as the host's" 0 "" \
    bash -c "! '$PYLON' -p $PQPORT '$USER_NAME@127.0.0.1' true 2>&1 >/dev/null | grep -q '^  '"
check "hostile host: a banner is no refusal frame" 0 "^frames: 4,1$" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
evil stderr-refusal
check "hostile host: its error output is no refusal frame" 0 "^frames: 4,1$" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
evil stderr-refusal
check "hostile host: its error output is marked as the host's" 0 "^stderr: \[host\] pylon: me@corp" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
evil methods-token
check "hostile host: a method name of its choosing is not in the refusal" 0 "also accepts another method;" \
    bash -c "python3 '$FRAMES' '$PYLON' -p $PQPORT '$USER_NAME@127.0.0.1' | grep -v evil.example"
evil methods-inject
check "hostile host: a real refusal comes as frame 11, method names unshown" 0 "^refusal: .*accepted none of the agent's keys" \
    python3 "$FRAMES" "$PYLON" -p $PQPORT "$USER_NAME@127.0.0.1"
evil flood-after-reply
check "hostile host: a command's output past its bound ends the run, not memory" 1 "more than 1048576 bytes" \
    bash -c "RESID_MEM_LIMIT=256 '$PYLON' authorize -p $PQPORT '$USER_NAME@127.0.0.1' '$(cut -d' ' -f1,2 user_ed25519.pub)' 2>&1"
kill $EV 2>/dev/null; wait $EV 2>/dev/null
else
    echo "skip pq: this Python's cryptography has no ML-KEM"
fi

# --- letting keys in: pylon authorize, user certificates, pin sharing --------
# The account's authorized_keys is home/.ssh/authorized_keys here (sshd's
# HOME for the session points at it), set up the way hand edits break it:
# Windows line endings, no final newline, writable by everyone.
mkdir -p home/.ssh
ssh-keygen -q -t ed25519 -N '' -C newkey -f user_new
ssh-keygen -q -t ed25519 -N '' -C userca -f user_ca
ssh-keygen -q -t ecdsa -N '' -C certkey -f user_cert
ssh-keygen -q -s user_ca -I t1 -n "$USER_NAME" -V -5m:+1h user_cert.pub
printf '# kept\r\n%s' "$(cat user_ed25519.pub)" > home/.ssh/authorized_keys
chmod 666 home/.ssh/authorized_keys; chmod 777 home/.ssh
AKF="$WORK/home/.ssh/authorized_keys" start_sshd "HostKey $WORK/host_ed25519" "SetEnv HOME=$WORK/home"
ssh-add -D -q; ssh-add -q user_new
check "authorize: a refused key is named with the command that lets it in" 1 "pylon authorize -p $PORT $USER_NAME@127.0.0.1 '$(cut -d' ' -f1,2 user_new.pub) newkey'" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
ssh-add -q user_ed25519
check "authorize: adds the agent's other key" 0 "added ssh-ed25519 $(fp user_new.pub) newkey" \
    "$PYLON" authorize -p $PORT "$USER_NAME@127.0.0.1"
check "authorize: Windows line endings are gone, the old file kept" 0 "" \
    bash -c "! grep -q \$'\r' home/.ssh/authorized_keys && grep -q \$'\r' home/.ssh/authorized_keys.pylon-backup"
check "authorize: nothing was removed" 0 "" \
    bash -c "grep -qx '# kept' home/.ssh/authorized_keys && grep -qF '$(cut -d' ' -f2 user_ed25519.pub)' home/.ssh/authorized_keys"
check "authorize: no one else can write ~/.ssh or the file" 0 "" \
    bash -c 'test "$(stat -c %a home/.ssh)" = 755 && test "$(stat -c %a home/.ssh/authorized_keys)" = 644'
check "authorize: a second run changes nothing" 0 "present ssh-ed25519 $(fp user_new.pub)" \
    "$PYLON" authorize -p $PORT "$USER_NAME@127.0.0.1" "$(cat user_new.pub)"
check "authorize: options before a key are refused" 2 "without authorized_keys options" \
    "$PYLON" authorize -p $PORT "$USER_NAME@127.0.0.1" "from=\"10.0.0.1\" $(cat user_new.pub)"
ssh-add -D -q; ssh-add -q user_new
check "authorize: the added key logs in" 0 "via-new-key" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo via-new-key"
ssh-add -D -q; ssh-add -q user_cert
check "user certificate: refused while the host does not trust its CA" 1 "pylon authorize --ca -p $PORT $USER_NAME@127.0.0.1 '$(cut -d' ' -f1,2 user_ca.pub)'" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
ssh-add -q user_new
check "user certificate: authorize --ca trusts the CA for this user" 0 "added CA ssh-ed25519 $(fp user_ca.pub)" \
    "$PYLON" authorize --ca -p $PORT "$USER_NAME@127.0.0.1" "$(cat user_ca.pub)"
ssh-add -d -q user_new.pub
check "user certificate: logs in" 0 "via-user-cert" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" "echo via-user-cert"
check "user certificate: sshd accepted the certificate" 0 "" \
    grep -q "Accepted publickey for $USER_NAME .* ECDSA-CERT" sshd.log
ssh-keygen -q -s user_ca -I t2 -n someone-else -V -5m:+1h user_cert.pub
ssh-add -D -q; ssh-add -q user_cert
check "user certificate: one for another user is not offered" 1 "not for $USER_NAME" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" true
check "share: the pin as a payload" 0 "pylon-hostkey/1 127.0.0.1:$PORT $(fp host_ed25519.pub)" \
    "$PYLON" share -p $PORT 127.0.0.1
check "share: the payload pins the host on another device" 0 "pinned" \
    env PYLON_HOME="$WORK/other-device" "$PYLON" pin -p $PORT "$("$PYLON" share -p $PORT 127.0.0.1 | head -1)"
if command -v zbarimg > /dev/null; then
    "$PYLON" share -p $PORT 127.0.0.1 > share.txt
    python3 - share.txt share.pbm <<'PY'
import re, sys
rows = []
for l in open(sys.argv[1], encoding='utf-8'):
    l = re.sub(r'\x1b\[[0-9;]*m', '', l.rstrip('\n'))
    if not l or l.startswith('pylon-hostkey'): continue
    rows += [[1 if c in '█▀' else 0 for c in l], [1 if c in '█▄' else 0 for c in l]]
w, s = max(len(r) for r in rows), 6
with open(sys.argv[2], 'w') as o:
    o.write(f"P1\n{w * s} {len(rows) * s}\n")
    for r in rows:
        line = ' '.join(str(v) for v in r for _ in range(s))
        for _ in range(s): o.write(line + '\n')
PY
    check "share: the QR code reads back as the payload" 0 "" \
        bash -c 'test "$(zbarimg -q --raw share.pbm)" = "$(head -1 share.txt)"'
fi
ssh-add -D -q; ssh-add -q user_ed25519
start_sshd "HostKey $WORK/host_ed25519"

# --- hostile servers (refused before any key exchange completes) -------------
hostile() {   # scenario expected-substring [pylon options]
    local hp=$((PORT + 1))
    python3 "$HOSTILE" $hp "$1" & local pid=$!
    sleep 0.4
    check "hostile: $1"                        1 "$2" \
        "$PYLON" pin ${3:-} -p $hp 127.0.0.1 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    kill $pid 2>/dev/null; wait $pid 2>/dev/null
}
hostile no-strict    "strict key exchange"
hostile ignore-first "first packet is not KEXINIT"
hostile huge-length  "malformed packet"
hostile long-banner  "banner line is too long"
hostile ssh1         "does not speak SSH 2.0"
hostile bad-padding  "malformed packet"
hostile ignore-in-kex "unexpected message during key exchange" --allow-no-strict

# --- post-quantum required where it was had, keepalive, -R limits, ssh_config,
# --- command-line basics, connection errors ---------------------------------
# Ports PORT+30 and up. Cases that would disturb the suite's pins or
# records use a PYLON_HOME of their own.
start_sshd "HostKey $WORK/host_ed25519"
TESTS_DIR="$(dirname "$HOSTILE")"
check "cli: --version"                         0 "^pylon 1.0.0$" \
    "$PYLON" --version
check "cli: -h prints the usage on standard output, exit 0" 0 "usage: pylon" \
    bash -c "'$PYLON' -h 2>/dev/null"
check "cli: -l USER gives the user"            0 "l-ok" \
    "$PYLON" -p $PORT -l "$USER_NAME" 127.0.0.1 "echo l-ok"
check "cli: USER@HOST wins over -l"            0 "at-wins" \
    "$PYLON" -p $PORT -l nobody-here "$USER_NAME@127.0.0.1" "echo at-wins"
check "cli: -t runs COMMAND on a pseudo-terminal" 0 "/dev/pts/" \
    bash -c "'$PYLON' -t -p $PORT '$USER_NAME@127.0.0.1' tty < /dev/null"
check "cli: a COMMAND without -t has none"     1 "not a tty" \
    "$PYLON" -p $PORT "$USER_NAME@127.0.0.1" tty
check "cli: -T runs the shell without one, from a pipe" 0 "notty-ok" \
    bash -c "printf 'tty; echo notty-ok\n' | '$PYLON' -T -p $PORT '$USER_NAME@127.0.0.1'"
check "cli: -t with no COMMAND is refused"     2 "-t runs a COMMAND" \
    "$PYLON" -t -p $PORT "$USER_NAME@127.0.0.1"

# Connection errors: the runtime reports no socket error, so a refusal and
# an unresolvable name are told apart by the lookup and the time taken.
check "connect: nothing listening is a refusal" 1 "refused, or the host is unreachable" \
    "$PYLON" -p $((PORT + 39)) "$USER_NAME@127.0.0.1" true
check "connect: a name that does not resolve says so" 1 "no such host\|could not be looked up" \
    env PYLON_DNS=127.0.0.1:9 RESID_RESOLV_CONF="nameserver 127.0.0.1" "$PYLON" -p $PORT "$USER_NAME@no-such-host.invalid" true

# ~/.ssh/config (-F here): an alias leads to its HostName, User and Port,
# and host trust is the HostName's: a pin under the alias counts for nothing.
cat > ssh_cfg <<EOF
Host pyl-alias
    HostName 127.0.0.1
    User $USER_NAME
    Port $PORT
    ProxyCommand false
    LocalCommand touch $WORK/localcommand-ran
Host pyl-jumped
    HostName 127.0.0.1
    User $USER_NAME
    Port $PORT
    ProxyJump pyl-alias
Host pyl-twohop
    HostName 127.0.0.1
    ProxyJump a@b,c@d
EOF
check "config: an alias's HostName, User and Port" 0 "cfg-ok" \
    "$PYLON" -F ssh_cfg pyl-alias "echo cfg-ok"
check "config: ProxyCommand and LocalCommand are never run" 0 "" \
    test ! -e "$WORK/localcommand-ran"
check "config: the command line's -p wins"    1 "port $((PORT + 39))" \
    "$PYLON" -F ssh_cfg -p $((PORT + 39)) pyl-alias true
check "config: ProxyJump through an alias"     0 "cfg-jump-ok" \
    "$PYLON" -F ssh_cfg pyl-jumped "echo cfg-jump-ok"
check "config: more than one hop is refused"   2 "one jump host" \
    "$PYLON" -F ssh_cfg "$USER_NAME@pyl-twohop" true
check "config: -F none reads no file"          2 "give the user" \
    "$PYLON" -F none pyl-alias true
CFGH="$WORK/cfg-home"; mkdir -p "$CFGH"
grep "^127.0.0.1:$PORT " "$PYLON_HOME/known_hosts" | sed "s/^127.0.0.1:$PORT /pyl-alias:$PORT /" > "$CFGH/known_hosts"
check "config: trust is the HostName's, never the alias's" 1 "does not trust a key on first use" \
    env PYLON_HOME="$CFGH" "$PYLON" -F ssh_cfg pyl-alias true
check "config: pin through an alias pins the HostName" 0 "pinned 127.0.0.1:$PORT" \
    env PYLON_HOME="$CFGH" "$PYLON" pin -F ssh_cfg pyl-alias "$(fp host_ed25519.pub)"
check "config: then the alias connects under the HostName's pin" 0 "cfg-pinned" \
    env PYLON_HOME="$CFGH" "$PYLON" -F ssh_cfg pyl-alias "echo cfg-pinned"

# Post-quantum key exchange, sticky per host and port (a jump host has its
# own record). The host is reached as localhost through 127.0.0.1 as the
# jump host: two names, two records.
if ssh -Q kex 2>/dev/null | grep -qx mlkem768x25519-sha256; then
    PQH="$WORK/pq-home"; mkdir -p "$PQH"
    sed -n "s/^127.0.0.1:$PORT /&/p; s/^127.0.0.1:$PORT /localhost:$PORT /p" "$PYLON_HOME/known_hosts" > "$PQH/known_hosts"
    pq() { env PYLON_HOME="$PQH" "$PYLON" "$@"; }
    check "pq: a post-quantum login records the host" 0 "pq-first" \
        pq -p $PORT "$USER_NAME@127.0.0.1" "echo pq-first"
    check "pq: the record is shown"            0 "127.0.0.1:$PORT: post-quantum key exchange required" \
        pq pq -p $PORT 127.0.0.1 show
    check "pq: the records are the owner's alone (0600)" 0 "600" \
        stat -c %a "$PQH/pq_hosts"
    check "pq: through a jump host, both are recorded" 0 "pq-jump" \
        pq -J "$USER_NAME@127.0.0.1:$PORT" -p $PORT "$USER_NAME@localhost" "echo pq-jump"
    check "pq: the jump host and the target have a record each" 0 "^2$" \
        grep -c " require " "$PQH/pq_hosts"
    start_sshd "HostKey $WORK/host_ed25519" "KexAlgorithms curve25519-sha256"
    : > sshd.log
    check "pq: a classical-only server is then refused" 1 "OFFERS NO POST-QUANTUM KEY EXCHANGE" \
        pq -p $PORT "$USER_NAME@127.0.0.1" true
    check "pq: the refusal names the fix"      1 "pylon pq -p $PORT 127.0.0.1 allow-classical" \
        pq -p $PORT "$USER_NAME@127.0.0.1" true
    check "pq: only the hybrid was offered (no classical exchange began)" 0 "" \
        grep -q "no matching key exchange method" sshd.log
    check "pq: the jump host is refused under its own record" 1 "jump host 127.0.0.1: THE SERVER OFFERS NO POST-QUANTUM" \
        pq -J "$USER_NAME@127.0.0.1:$PORT" -p $PORT "$USER_NAME@localhost" true
    check "pq: allow-classical clears the record" 0 "classical key exchange allowed" \
        pq pq -p $PORT 127.0.0.1 allow-classical
    check "pq: then the classical server lets it in" 0 "classical-ok" \
        pq -p $PORT "$USER_NAME@127.0.0.1" "echo classical-ok"
    check "pq: a classical login records nothing" 0 "no record" \
        pq pq -p $PORT 127.0.0.1
    check "pq: the target keeps its own record behind a jump host" 1 "allow-classical" \
        pq -J "$USER_NAME@127.0.0.1:$PORT" -p $PORT "$USER_NAME@localhost" true
    check "pq: --require-pq refuses a classical server with no record" 1 "require-pq refuses classical" \
        pq --require-pq -p $PORT "$USER_NAME@127.0.0.1" true
    check "pq: require records it by hand"     0 "post-quantum key exchange required" \
        pq pq -p $PORT 127.0.0.1 require
    check "pq: and the classical server is refused again" 1 "OFFERS NO POST-QUANTUM" \
        pq -p $PORT "$USER_NAME@127.0.0.1" true
    check "pq: the changes are in the pin history" 0 "pq-allow-classical 127.0.0.1:$PORT" \
        pq history 127.0.0.1:$PORT
    start_sshd "HostKey $WORK/host_ed25519"
    check "pq: --require-pq against a post-quantum server" 0 "pq-required-ok" \
        pq --require-pq -p $PORT "$USER_NAME@127.0.0.1" "echo pq-required-ok"
else
    echo "skip pq records: this sshd ($("$SSHD" -V 2>&1 | head -1)) has no mlkem768x25519-sha256"
fi

# Keepalive: a link that stops carrying anything (stall_proxy.py, pinned
# under the proxy's port) ends after three unanswered keepalives, here one
# second apart (PYLON_TEST_KEEPALIVE_SECS); one that answers stays up.
SP=$((PORT + 30))
grep "^127.0.0.1:$PORT " "$PYLON_HOME/known_hosts" | sed "s/^127.0.0.1:$PORT /127.0.0.1:$SP /" >> "$PYLON_HOME/known_hosts"
python3 "$TESTS_DIR/stall_proxy.py" $SP $PORT 3 > /dev/null 2>&1 & STALL=$!
sleep 0.5
check "keepalive: -N ends when the link goes silent, exit 255" 255 "no answer from 127.0.0.1 for 3 s; the connection is gone" \
    env PYLON_TEST_KEEPALIVE_SECS=1 timeout 30 "$PYLON" -p $SP -N -L $((PORT + 31)):127.0.0.1:9 "$USER_NAME@127.0.0.1"
check "keepalive: the app hears a dead link as frame 6, state 2" 0 "frame 6 state 2: no answer from 127.0.0.1 for 3 s" \
    python3 - "$PYLON" $SP "$USER_NAME@127.0.0.1" <<'PY'
import os, struct, subprocess, sys, threading
env = dict(os.environ, PYLON_TEST_KEEPALIVE_SECS="1")
# Standard input stays open (an app that is still there); only the link dies.
p = subprocess.Popen([sys.argv[1], "--app", "-p", sys.argv[2], sys.argv[3]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
threading.Timer(30, p.kill).start()
out = p.stdout.read()
p.wait()
i = 0
while i + 5 <= len(out):
    t, n = out[i], struct.unpack(">I", out[i + 1:i + 5])[0]
    body = out[i + 5:i + 5 + n]
    if t == 6:
        print(f"frame 6 state {body[0]}: {body[1:].decode(errors='replace')}")
    i += 5 + n
print(f"exit {p.returncode}")
sys.exit(0 if p.returncode == 255 else 1)
PY
kill $STALL 2>/dev/null; wait $STALL 2>/dev/null
: > sshd.log
check "keepalive: answered keepalives keep the link up" 124 "" \
    env PYLON_TEST_KEEPALIVE_SECS=1 timeout 5 "$PYLON" -p $PORT -N -L $((PORT + 31)):127.0.0.1:9 "$USER_NAME@127.0.0.1"
check "keepalive: sshd received keepalive@openssh.com" 0 "" \
    grep -q "keepalive@openssh.com" sshd.log

# -R against a hostile server (evil_server.py): a flood of forwarded-tcpip
# opens is capped at 64 channels at once, the rest refused with reason 4
# (resource shortage); a destination that never answers holds the loop for
# one connect, after which its connections are refused at once.
if python3 -c "from cryptography.hazmat.primitives.asymmetric import mlkem" 2>/dev/null; then
    EVP=$((PORT + 32)); EVSEED=0708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20212223242526
    EVH="$WORK/evil-home"; mkdir -p "$EVH"
    EVFP=$(python3 -c "
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
import hashlib, base64, struct
pk = ed25519.Ed25519PrivateKey.from_private_bytes(bytes.fromhex('$EVSEED')).public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
b = struct.pack('>I', 11) + b'ssh-ed25519' + struct.pack('>I', 32) + pk
print('SHA256:' + base64.b64encode(hashlib.sha256(b).digest()).decode().rstrip('='))")
    evil2() { [ -n "${EV2:-}" ] && { kill $EV2 2>/dev/null; wait $EV2 2>/dev/null; }; python3 "$TESTS_DIR/evil_server.py" $EVP $EVSEED "$1" > evil2.log 2>&1 & EV2=$!; sleep 0.5; }
    evil2 ok
    env PYLON_HOME="$EVH" "$PYLON" pin -p $EVP 127.0.0.1 "$EVFP" > /dev/null
    # A destination that takes every connection and holds it.
    DEST=$((PORT + 33))
    python3 -c "
import socket, time
l = socket.socket(); l.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); l.bind(('127.0.0.1', $DEST)); l.listen(512)
held = []
while True: held.append(l.accept()[0])" & HOLD=$!
    evil2 rfwd-flood
    check "-R: a flood of opens is capped at 64, the rest refused (resource shortage)" 1 "" \
        env PYLON_HOME="$EVH" timeout 30 "$PYLON" -p $EVP -N -R $((PORT + 34)):127.0.0.1:$DEST "$USER_NAME@127.0.0.1"
    check "-R: 64 confirmed, 36 refused with reason 4" 0 "rfwd-flood: 64 confirmed, 36 refused with reason 4" \
        cat evil2.log
    # A destination that never answers: its backlog is full and nothing accepts.
    SLOW=$((PORT + 35))
    python3 -c "
import socket, time
l = socket.socket(); l.bind(('127.0.0.1', $SLOW)); l.listen(0)
c = socket.socket(); c.connect(('127.0.0.1', $SLOW))
time.sleep(600)" & SLOWL=$!
    sleep 0.3
    evil2 rfwd-slow
    check "-R: a silent destination holds the loop once, not once per open" 1 "" \
        env PYLON_HOME="$EVH" timeout 80 "$PYLON" -p $EVP -N -R $((PORT + 36)):127.0.0.1:$SLOW "$USER_NAME@127.0.0.1"
    check "-R: all 5 refused (connect failed) within one connect's time" 0 "" \
        python3 -c "
import re, sys
m = re.search(r'rfwd-slow: 0 confirmed, 5 refused with reason 2, in (\d+) s', open('evil2.log').read())
print(m.group(0) if m else open('evil2.log').read()); sys.exit(0 if m and int(m.group(1)) <= 40 else 1)"
    evil2 silent-after-auth
    check "keepalive: a server that answers nothing after the login" 255 "no answer from 127.0.0.1 for 3 s" \
        env PYLON_HOME="$EVH" PYLON_TEST_KEEPALIVE_SECS=1 timeout 30 "$PYLON" -p $EVP -N -L $((PORT + 37)):127.0.0.1:9 "$USER_NAME@127.0.0.1"
    kill $EV2 $HOLD $SLOWL 2>/dev/null; wait $EV2 $HOLD $SLOWL 2>/dev/null
else
    echo "skip -R limits: this Python's cryptography has no ML-KEM (evil_server.py needs it)"
fi
start_sshd "HostKey $WORK/host_ed25519"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
