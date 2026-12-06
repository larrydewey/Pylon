# Pylon

A security-first remote terminal: SSH, file transfer, port forwarding and
roaming sessions, meant to replace Termius, ConnectBot, JuiceSSH and the
SSH side of Termux.

- **Strict SSH to every server.** A small modern subset (ML-KEM-768 +
  X25519 hybrid, curve25519, AEAD
  ciphers only, Ed25519/ECDSA/RSA-SHA2), strict key exchange (the Terrapin
  fix) required, no trust on first use, host keys pinned only against a
  fingerprint you obtained out of band (pasted, or scanned as a QR code),
  a host certificate, or SSHFP records Pylon validates with DNSSEC itself.
- **No keys in Pylon.** Every signature comes from
  [Symbolon](https://github.com/larrydewey/symbolon) (threshold keys, a
  consent sheet per signature), bound to the session and the host key
  (`session-bind@openssh.com`, `publickey-hostbound-v00@openssh.com`), so a
  host can never obtain a signature usable elsewhere. Pylon also works
  without Symbolon (a hardware key, another agent, or an imported key
  file), behind an explicit warning of what that gives up (SPEC 7.6).
- **Pylon-to-Pylon when possible.** After an SSH login, Pylon can push a
  signed, hash-verified `pylond` to the host over the same connection and
  move the session onto a roaming, post-quantum, forward-secret UDP
  protocol whose keys are agreed inside the verified SSH connection and
  bound to it (its exchange hash and the host key verified, SPEC 9.7), with persistent sessions you can
  re-attach from any of your devices (phase 2).

An illustrated overview is at <https://larrydewey.github.io/Pylon/> (source in `docs/`).

The protocol code is written in [Resid](https://github.com/larrydewey/Resid).
The design is in [SPEC.md](SPEC.md).

## Status

Phase 0: the SSH transport core and the `pylon` command-line client.

| | |
|---|---|
| Key exchange | `mlkem768x25519-sha256` (post-quantum hybrid, ML-KEM-768 from Resid) first, then `curve25519-sha256`; strict kex and ext-info. Once a host negotiates the hybrid, Pylon records it (`$PYLON_HOME/pq_hosts`, 0600) and from then on offers that host nothing else: a server that later offers only classical key exchange is refused before any key exchange, naming the way out (`pylon pq [-p PORT] HOST allow-classical`); `pylon pq HOST require` sets the record by hand, `show` displays it, `--require-pq` refuses classical key exchange for one connection; each host and port, jump hosts included, has its own record; a connection that started post-quantum never rekeys to a classical method |
| Host keys | `ssh-ed25519`, `ecdsa-sha2-nistp256/384`, `rsa-sha2-512/256` (RSA ≥ 2048) |
| Ciphers | `chacha20-poly1305@openssh.com`, `aes256-gcm@openssh.com`, `aes128-gcm@openssh.com` (AES-GCM first on CPUs with AES and carry-less multiply instructions, where it is several times faster) |
| Authentication | agent keys over `SSH_AUTH_SOCK`, session-bound, host-bound; OpenSSH user certificates the agent holds (offered first; expired ones and ones for another user are left out and named). A refused login names every key offered and the exact `pylon authorize` command that lets it in |
| Letting keys in | `pylon authorize [--ca] USER@HOST [KEY-LINE...]`, from a device that can already log in: appends keys (the agent's, or those given) to the account's `~/.ssh/authorized_keys` only if missing, never removes or rewrites one, and repairs what makes sshd ignore the file (Windows line endings, a missing final newline, modes others can write; ownership it cannot fix is reported). `--ca` trusts a CA's user certificates for USER (`cert-authority,principals="USER"`) |
| Sessions | exec (stdout, escaped stderr, exit status) and interactive shells on a pty (resize, paste); flow control both ways; rekeying started by either side (Pylon starts one after 1 GiB, an hour or 2^31 packets); keepalives (`keepalive@openssh.com` after 15 s of silence, in shells and `-N`; three unanswered end the connection with "no answer from HOST for 45 s" and exit status 255, and the app offers to reconnect) |
| Keystroke timing | obfuscated by default: 20 ms ticks, one-size chaff (PING or IGNORE), checked on the wire; `--no-obfuscate-keystrokes` opts out |
| Port forwarding | `-N` with `-L [127.0.0.1:]PORT:HOST:HOSTPORT`, `-D [127.0.0.1:]PORT` (SOCKS5, host names validated), `-R [localhost:]RPORT:HOST:HOSTPORT` (server binds loopback; only requested ports, each to its own destination); loopback binds only |
| Files | `pylon sftp USER@HOST[:DIR]`: an interactive browser (`ls`, `cd`, `stat`, `mkdir`, `rm [-r]`, `mv`, `cp [-r]`, `cut`/`copy` then `paste`, `get`, `put`, `lls`/`lcd`); moves and copies never replace what exists (a copy pasted beside its original becomes `NAME copy`), trees are walked without following symbolic links, a directory is never copied into itself, names shown escaped and typed back as `\xHH`; the app's Files page does the same over `pylon sftp --app` (downloads and uploads through Android's document picker, no storage permission). `pylon get USER@HOST:REMOTE LOCAL`, `pylon put [--force] LOCAL USER@HOST:REMOTE` (SFTP v3, many requests in flight so the link and not the round trip sets the speed; an IPv6 host in brackets, `USER@[ADDR]:REMOTE`); a local file is never replaced without `--force`, nor a remote one by `put` over SFTP; server messages shown escaped; over the Pylon protocol (`--pylond DIR`) resumable with `--resume` (per-chunk hashes, the whole file's hash checked) |
| Jump hosts | `-J USER@JUMP[:PORT]` on any command: the jump host is verified under its own pins, the target under its own, end to end through a direct-tcpip channel; no agent forwarding |
| Pylon protocol (experimental) | `--pylond DIR USER@HOST` (a terminal) or `--pylond DIR -N -L/-D/-R ...`: pushes the host's `pylond` build from DIR over SSH (hash-addressed, 0500 in a 0700 `~/.cache/pylon`), bootstraps a post-quantum UDP session through the SSH channel (to the address SSH reached: a host name, IPv4 or IPv6), closes SSH; terminals keep running in a per-user session daemon (`--sessions`, `--attach`, `--session ID`, `--ephemeral`), roam across address changes, rekey every 2 minutes, reconnect at once after the device slept and say so while the host does not answer (SPEC 9.8); packets padded to 64 bytes; silent to unauthenticated datagrams, and under load a cookie (`mac2`) before any asymmetric work (SPEC 9.7). Protocol version 2: the bootstrap is bound to the SSH session (pylond refuses a host key that is not its host's, so a bootstrap relayed from another server fails); rekeys switch keys only on the client's first packet under them (so they complete over slow paths); a new address is followed only after it answers a path challenge; a connection ends after 12 hours (the session kept for a fresh login); pylond shapes its echoes on 20 ms ticks with chaff while the client types. Modelled in ProVerif (`docs/model/pylon_v2.pv`); off by default until an external review |
| `pylond` releases | pushed only as a release signed by k of n pinned Ed25519 release keys, in an RFC 9162 transparency log (inclusion proof under a tree head signed by the log key, consistent with the newest head seen), with a release counter that never goes back; verified offline from the files shipped beside `pylond`, before anything reaches the host; `pylon pylond-check DIR [PROOF]`; `tools/release` makes keys, manifests, signatures, the log and proofs; code images reproducible (SPEC 8.2.1). Three release keys are pinned (any two sign) and one log key; every release since 0.2 ships its signed `pylond` builds, manifest and log proof; `--pylond-roots ROOTS` and `--pylond-unverified` (developer options, announced) push a local build |
| Host trust | pinned keys (`pylon pin HOST FINGERPRINT`, where FINGERPRINT is `SHA256:...`, `ssh-keygen -lf` output as arguments or pasted with `-`, or the QR payload `pylon-hostkey/1 HOST[:PORT] SHA256:...` of SPEC 6.1.4; re-pinning replaces the old key), host certificates from a CA you trust for the name (`pylon ca PATTERN 'ALG BASE64'`, PATTERN a host, `*.domain` or `*`; host type, exact principal, validity window and no critical options checked), or SSHFP records validated by Pylon's own DNSSEC validator from the IANA root anchors (RSA/SHA-256, ECDSA P-256/P-384, Ed25519; NSEC and NSEC3 denial; a secure match pins the key, anything insecure, bogus or indeterminate never does and is shown; `pylon sshfp HOST`; SPEC 6.4); a changed key names the old pin; `pylon history [HOST]`; `pylon share HOST` shows a host's pin as that QR payload (text and a QR code on the terminal) for another device to scan |
| Key material | `Secret(UInt(8))` throughout; K handled in constant time, including its mpint encoding (SPEC A, I4) |
| Local shell | `pylon-local` (SPEC 13): a shell on the device that cannot reach Pylon's files, the agent, Pylon's processes or the network. Linux: an empty environment and new user, mount, pid and network namespaces with a root of its own (system directories read-only, its own home at `~/.local/share/pylon-local/home`); Android: an `isolatedProcess` service (its own UID, no permissions, no storage), not yet verified on a device. No SSH from it yet |
| Links | web addresses in the terminal are underlined; a tap or click shows the site and the whole address exactly as it opens (ASCII only: `xn--` names, percent-encoding), warns of a user name before the site, look-alike letters, a numeric address or plain `http`, and opens it in the browser only when asked (SPEC 12). http and https only; OSC 8 hyperlinks stay plain text |
| App | several sessions to one host, numbered, with a switcher; sessions pylond keeps listed under Sessions (remembered across runs, or asked of the host with `pylon --app --sessions`, a fresh login) and picked up with a tap; a keys row of your choosing (navigation keys, F1-F12, symbols); pinch to zoom; saved commands; notifications in the background when a session ends or rings (the host's name only, nothing it sent); port forwards saved per host (on a phone, local ports open only after a warning that other apps can reach them); scrollback search (the search button or Ctrl+Shift+F: matches highlighted, stepped through as it scrolls back); a "Run on connect" command per host (such as `tmux new -A -s main`), typed once into each new shell; hosts imported from a pasted `~/.ssh/config` (Host, HostName, User, Port) or another Pylon's JSON export, and exported the same way (imported hosts are never pinned: each still needs its key pinned from a source you trust); on Android, an app lock with the screen lock (fingerprint, face or PIN on opening and after 0, 1 or 5 minutes away; nothing of your sessions shows until then, while they keep running); an SSH connection that stops answering its keepalives is reported, with "Reconnect (new shell)", a fresh login; the app's files are the owner's alone (0600), saved commands stored unencrypted (said so in the editor); Symbolon's signing requests accepted only from Symbolon's package |
| Linux desktop | the app as tabs and splits (SPEC 15): a session per pane, each resized to its pane, Ctrl+Shift shortcuts never sent to the host, closing a pane ends its session. `flutter build linux` needs GTK 3 development files |

Tested against OpenSSH 9.6, against OpenSSH 10.6p2 in CI (`openssh10`
workflow: built from source, the post-quantum hybrid negotiated with
OpenSSH itself), and the handshake against Dropbear 2022.83:
230 interoperability, interactive, timing, forwarding (-L/-D/-R), SFTP,
ProxyJump, Pylon protocol (terminals, re-attach, roaming, rekeying,
-L/-D/-R forwards, resumable files, cookies under load, padding),
`pylond` release (tampered builds and manifests, k-1 signatures,
unlogged releases, rollback, forked logs), post-quantum, SSHFP/DNSSEC
(against a signed test root served by `tests/dnssec_zone.py`),
out-of-band pinning and hostile-server cases in `tests/interop.sh`,
known-answer tests for the key derivation in `tests/kex_test.resid`, the
transparency log against the Certificate Transparency reference vectors
in `tests/release_test.resid`, the DNSSEC validator over recorded signed
answers and published known answers in `tests/dnssec_test.resid`, and a
mutation fuzzer in `tests/fuzz_proxy.py`. The DNSSEC validator meets the
real root weekly in CI (`dnssec-live` workflow, `tests/dnssec_live.sh`:
each name's verdict compared with a validating resolver's).

Without an sshd that has ML-KEM (OpenSSH before 9.9), the hybrid is
checked against a reference server built on OpenSSL's primitives
(`tests/pq_server.py`). Open compiler warnings: SPEC Appendix A, I6.

## Build and use

Requires the Resid toolchain (`residc`, see the Resid README).

```sh
residc cli/pylon.resid -o build/pylon
residc cli/pylond.resid -o build/pylond   # optional: the Pylon protocol server
residc tools/release/release.resid -o build/pylon-release   # making pylond releases (SPEC 8.2.1)
residc cli/pylon_local.resid -o build/pylon-local   # optional: the local shell (SPEC 13)

# Pin a host: get its fingerprint out of band (its console:
# ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub), then
build/pylon pin example.org SHA256:...

# Run a command, signing with Symbolon's agent
eval "$(symbolon ssh-agent ~/.symbolon &)"   # or any session-bind capable agent
build/pylon alice@example.org uptime
```

### Getting access to a server

Two things, once per server:

1. **Pin the server's key**, so Pylon knows it is talking to the real
   machine. Pylon never trusts a key the first time it sees it. Get the
   fingerprint somewhere the network can't touch: the server's console
   (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`), its provider's
   web console, or another of your devices where the server is already
   pinned (`pylon share HOST` there shows a QR code; the app shows one
   under the host's *Share pin* and scans it on the *Pin* page). Then
   `pylon pin HOST FINGERPRINT-OR-PAYLOAD`. The key is pinned only if
   the server presents a matching one.
2. **Let your key in.** The server must list your public key in
   `~/.ssh/authorized_keys`. From a device that can already log in, run
   `pylon authorize USER@HOST 'KEY-LINE'` (a refused login prints this
   command with your key filled in). It appends the key and fixes what
   makes sshd ignore the file. Symbolon's keys are the same on every
   device of your quorum, so once one device is authorized, all are.
   With a Symbolon CA, `pylon authorize --ca USER@HOST 'CA-LINE'` once
   per server instead: Symbolon's certificates are then accepted, and
   new keys need no server changes.

Options: `-p PORT`, `-l USER`, `-t` (COMMAND on a pseudo-terminal), `-T` (the shell without one; input may be a pipe), `-F FILE` / `-F none`, `--require-pq`, `-h`/`--help`, `--version`, `--allow-no-strict` (exception for a target server
without the Terrapin fix, shown as a warning; never applied to a `-J` jump host), `--no-obfuscate-keystrokes`, `-N -L
[127.0.0.1:]PORT:HOST:HOSTPORT`, `-D [127.0.0.1:]PORT`, `-R
[localhost:]RPORT:HOST:HOSTPORT` (each repeatable), `-J USER@JUMP[:PORT]`, `--pylond DIR` (experimental, a terminal or `-N` with `-L`/`-D`/`-R`;
DIR holds `pylond-x86_64`/`pylond-aarch64` and their signed release,
`pylond.release` and `pylond.proof`), `--pylond-roots ROOTS` and
`--pylond-unverified` (developer options for a local `pylond`). With no COMMAND, `pylon
USER@HOST` opens an interactive shell. `~/.ssh/config` is read for
`Host` (with `*`, `?`, `!`), `HostName`, `User`, `Port` and a one-hop
`ProxyJump`, and nothing else (no Include, ProxyCommand, LocalCommand or
Match); command-line values win, and host trust (pins, CAs, SSHFP, the
post-quantum record) always applies to the resolved HostName, never the
alias. `-R`: a server may hold at most 64 forwarded connections open at
once (more are refused as a resource shortage), and a destination that is
slow to fail is refused at once for 30 s. Connection errors say whether
the name did not resolve, nothing answered in time, or the connection was
refused or unreachable. Pinned keys live in
`$PYLON_HOME/known_hosts` (default `~/.config/pylon/known_hosts`). A host
with no pin is looked up for SSHFP records through the resolvers of
`/etc/resolv.conf` (or `PYLON_DNS=IP[:PORT],...`); Pylon checks every
signature itself, so the resolver need not be trusted. Where there is no
`/etc/resolv.conf` (Android), `RESID_RESOLV_CONF` carries its text: the
app sets it from the active network, so host names and search domains
work there as they do on the desktop.

## Tests

```sh
tests/interop.sh build/pylon      # needs sshd, ssh-keygen, ssh-agent, python3;
                                  # uses build/pylond and build/pylon-release when present
residc test tests/kex_test.resid  # key derivation known answers
residc test tests/rekey_test.resid # when Pylon rekeys; sequence numbers never wrap
residc test tests/proto_test.resid # Pylon protocol: bootstrap, handshake, replay, padding, cookies
residc test tests/term_test.resid  # the terminal emulator core
residc test tests/release_test.resid # pylond releases: Merkle log, proofs, quorum, rollback
tests/local_shell.sh build         # the local shell can't read PYLON_HOME or reach SSH_AUTH_SOCK
(cd app && flutter test)           # the app: keys, frames, tabs and splits, the local shell's backend
residc test tests/dnssec_test.resid # the DNSSEC validator (fixtures: tests/dnssec_zone.py fixtures FILE)
residc test tests/oob_test.resid   # out-of-band fingerprints and the QR payload
residc test tests/addr_test.resid  # IPv4/IPv6 literals, hosts, datagram headers
residc test tests/sftp_test.resid  # how much an SFTP transfer keeps in flight

# Fuzzing through a mutating proxy in front of a running sshd (port 2222),
# with the host pinned under the proxy's port:
FUZZ_PORT=2299 FUZZ_EXPECT=ok tests/fuzz_proxy.py 200 2222 -- build/pylon -p {port} USER@127.0.0.1 echo ok
```

## Layout

- `core/` the SSH client core: wire types, packet ciphers, key exchange,
  host keys, transport, agent client, user authentication, sessions,
  pinned hosts.
- `cli/` the `pylon` command, `pylon-term` (the confined emulator),
  `pylon-local` (the local shell's launcher) and `pylond`.
- `tools/release/` `pylon-release`, for signed, logged `pylond` releases.
- `app/` the Flutter app (Android, Linux desktop).
- `tests/` interoperability tests and a hostile server.

## License

MIT; see [LICENSE](LICENSE). The Android app includes [ZXing](https://github.com/zxing/zxing)'s
core library (it decodes the QR code of a shared pin), under the Apache
License 2.0: its license and notice are in
[app/android/app/src/main/assets/third_party/zxing](app/android/app/src/main/assets/third_party/zxing),
and in the APK under `assets/third_party/zxing/`. The app's QR codes are
drawn with the Dart `qr` package (BSD-3-Clause).
