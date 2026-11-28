# Pylon protocol v1: proving it out

What was done to check the protocol of SPEC 9.7 (`core/proto.resid`,
`core/link.resid`, `cli/pylond.resid`), what it showed, and what to change
before the protocol is turned on by default (SPEC 16, H9).

## 1. What was checked

| Check | Result |
|---|---|
| Independent implementation from SPEC 9.7 (`tests/pylon_ref.py`, pyca/cryptography) | Bootstrap, handshake, data, LIST, SHELL and a TCP forward work against the real pylond, byte for byte. It runs in `tests/interop.sh`. |
| SPEC 9.7 against the code | 6 gaps, now written into 9.7: reserved bytes after each type, the `h` chain, KK rather than IK, the unchecked response mac1, 63-bit counters, how load is counted. Zero padding is not checked (harmless: it is under the AEAD). |
| 14 attacks on a live pylond (replay, tampering, no mac1, amplification, reflection, rekey storm, index collision, roaming, counter 2^63, malformed data, absurd frames, cookie reuse from another address, a shared client static) | pylond stayed up through all of them, including 500 random authenticated frames. It is silent to anything without mac1, and no unauthenticated reply is larger than the packet that caused it: 0.91 for a response, 0.04 for a cookie. Findings are in §3. |
| Symbolic model (`pylon_v1.pv`, plus `_quantum`, `_kci` and `_splice` variants) | Written, **not yet run**: building ProVerif here was not permitted. Run it with `proverif docs/model/pylon_v1.pv` (ProVerif 2.05). The expected results are stated in each file. |
| Design review against Noise IKpsk2/KK, WireGuard, PQ-WireGuard, Rosenpass, Mosh and QUIC | §2 to §4 |
| Measurements | Handshake round trip 1.5 ms on loopback (ML-KEM encapsulation and 4 X25519 on pylond). A 1-byte payload costs 96 bytes on the wire. |

## 2. What the handshake gives

Both statics are known from the bootstrap and neither is sent, so this is
Noise KK with the psk mixed in twice and an ephemeral ML-KEM:
`-> e, es, ss, psk` / `<- e, ekem, ee, se, psk`.

| Property | v1 |
|---|---|
| Secrecy and forward secrecy (classical) | Past sessions survive the loss of the psk, `S` and `c`: ee and the ephemeral KEM are erased after each handshake. |
| Harvest now, decrypt later | A recorded session falls only if ML-KEM-768 falls. The psk adds a second post-quantum layer. |
| Mutual authentication | Rests on the psk plus a static: an init needs psk plus `c` or `S`; a response needs psk plus `S`. |
| Key-compromise impersonation | psk plus `c` cannot impersonate pylond. psk plus `S` can forge an init and **poison the stored timestamp** (permanent DoS), but cannot read data. |
| Identity hiding | Better than WireGuard: no static key on the wire, and a new `c` for each bootstrap. |
| Post-quantum authentication | Through the psk, which travels inside SSH. SSH's host and user signatures are classical, so an attacker with a quantum computer, active at login time, wins. That is no worse than SSH itself. |
| Binding to SSH | Missing. A malicious host M that can run code as the principal on another host T can relay the bootstrap and the UDP, so the user types into T while believing it is M (identity misbinding; confidentiality is kept). |
| Key confirmation | The client has it, explicitly. pylond switches keys when it *answers* an init, without confirmation. |

## 3. Findings (severity after review)

| Id | Severity | Finding | State |
|---|---|---|---|
| PR-1 | Medium | **Live links never expire.** The psk has no lifetime, so a link keeps rekeying forever and revoking a key in `authorized_keys` never ends it (SPEC 10.4's 12 hours, G9). | open: P0 |
| PR-2 | Medium | **Roaming redirect without path validation.** An on-path attacker races a copy of an authenticated packet, or of an init (pylond also moves on an accepted init, `link_rekeyed`), from a spoofed source. pylond then sends the session, including go-back-N retransmissions of up to 256 KiB per stream, to the victim until the client's next packet. Reproduced (`a_roaming`). | open: P0 |
| PR-3 | Medium | **Rekey livelock on slow paths.** The client resends its init every second with new ephemerals and accepts a response only to the latest. pylond switches keys on every init and keeps one key slot. With RTT above 1 s, no rekey completes and the link dies after 3 minutes. | open: P0 |
| PR-4 | Low | The timestamp is the wall clock: a backward step blocks rekeys until the clock catches up, and a forward step poisons the stored stamp. | open: P1 |
| PR-5 | Low | The replay check of an init runs after all of the asymmetric work: each replayed init costs ML-KEM plus 4 X25519, and 9 per second push every client into cookies, since the counter is global. | open: P1 |
| PR-6 | Low | pylond neither batches nor chaffs: each keystroke's echo leaves one round trip later, so the server's direction reveals the timing the client hides. | open: P1 |
| PR-7 | Low | Counters C and C + 2^63 shared a nonce (`le64` drops bit 63). | **fixed** (pylond refuses bit 63; `tests/proto_test.resid`) |
| PR-8 | Info | The transcript omits `c_pub`, both indices, the KEM ciphertext in the KDF, and `ek`/`ct` in the psk's info. No attack found; a v2 should include them. | P1 |
| PR-9 | Info | Receiver indices are 31-bit random, never checked for uniqueness. | P1 |

## 4. Improvements, in order

**P0, before default-on**

1. **Peer lifetime.** Drop a peer 12 hours after its bootstrap (`Peer.born`, unused today). The client re-bootstraps over a fresh SSH login and says why. Test: a test hook that shortens the lifetime; rekeys stop being answered and the client exits with the message.
2. **Key slots and a working rekey.**
   - pylond keeps current, next and previous keys, and promotes next on the first packet under it.
   - The client keeps its last 3 pending inits, retries at max(1 s, 2 SRTT) with backoff, and sends a PING straight after a handshake.
   - Test: netem with 1.5 s RTT and 30% loss; rekeys succeed and no stream stalls longer than 2 RTT.
3. **Path validation.**
   - Never roam on an init.
   - On data from a new address, send `PATH_CHALLENGE` (8 random bytes) and move only on the matching `PATH_RESPONSE`.
   - Until then, send no more than 3 times what that address sent, and no retransmissions.
   - Test: a spoofed race; bytes sent to the victim stay at or under 3 times what it sent.

**P1**

4. **Bind the bootstrap to SSH.**
   - hello: `PYLON2 | c | ek | H | host key blob`.
   - psk info: `H | SHA-256(host key) | c | s | SHA-256(ek) | ct | sid`.
   - pylond refuses a host key that is not one of its `/etc/ssh/ssh_host_*_key.pub`.
   - Stronger option: an SSHSIG (`bootstrap@pylon`) over the same values, checked against `authorized_keys`.
   - Test: a relay through `tests/evil_server.py` to a second pylond fails.
5. **A counter, not the clock.** The sealed stamp becomes `counter (8) | wall (4)`: counter strictly increasing, wall within a day.
6. **Check the stamp before the asymmetric work** (as WireGuard does), and rate-limit per source rather than globally.
7. **Server-side keystroke shaping.** While the client chaffs, pylond sends on a 20 ms tick, with chaff on empty ticks.
8. **Wire v2 transcript.** Mix `c_pub`, both indices and `ct` in; MixKeyAndHash the psk; give it a true Noise name; publish known-answer vectors from `tests/pylon_ref.py`.
9. **Channel-bound attach.** Once tickets exist (10.4), an `attach@pylon` signature covers an exporter of the session key, so it cannot be replayed on another link. ATTACH ids become random 64-bit.

**P2**

10. **Header protection.** Mask type, index and counter under a psk-derived key, and pad handshakes to random sizes, so nothing on the wire identifies Pylon.
11. **Stateless responder.** Rosenpass-style biscuits: pylond keeps no state between init and promotion.
12. **Per-device terminals.** A terminal remembers the bootstrap that made it; taking it from another device needs a fresh signature.

## 5. Further security

- **Post-quantum static authentication** for resumption without SSH: a KEM-based KK (Rosenpass-style static ML-KEM or McEliece encapsulations, or PQ-Noise `skem`), so tickets do not rest on classical SSH.
- **Hybrid signatures** (Ed25519 + ML-DSA-65) for attach and for pylond releases, once agents support them.
- **Hardware-bound tickets:** `(psk, c, s_pub, sid, expiry, counter)` sealed under a StrongBox/Keystore key that needs the user's authentication; pylond keeps only a hash of the ticket id.
- **Unlinkable migration:** several receiver indices per epoch, as QUIC connection IDs, so a new address cannot be linked to the old one.
- **Formal plan (H9):**
  1. Run `pylon_v1*.pv` now.
  2. Then a Tamarin model with a corruption lattice and a "DH broken" rule, proving injective agreement on (c, S, sid, H, host key, indices).
  3. A computational argument for the HMAC dual-PRF combiner.
  4. Differential tests of the code against the model's traces, starting from `tests/pylon_ref.py`.
