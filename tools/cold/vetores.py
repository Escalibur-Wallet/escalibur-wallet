"""Os vetores de Kit/Tests/EscaliburColdTests/Vetores.swift, tirados do trezorlib (a implementacao de referencia do
host THP) do repositorio do firmware, com chaves fixas. Rodar com o Python do firmware:
`source ~/projects/escalibur-cold/env.sh && python -I tools/cold/vetores.py > vetores.json`; o Vetores.swift e esse JSON
passado para Swift (mesmos nomes). Nao toca em aparelho nem em emulador."""
import hashlib, hmac, io, zlib
from noise.connection import NoiseConnection, Keypair
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from trezorlib import messages, protobuf
from trezorlib.thp import curve25519, cpace
from trezorlib.thp.message import Message

def enc(m):
    b = io.BytesIO(); protobuf.dump_message(b, m); return b.getvalue().hex()

def h(b): return b.hex()

out = {}
# CRC e pacotes
data = bytes(range(150))
out["crc"] = (h(b"123456789"), zlib.crc32(b"123456789"))
msg = Message(0x14, 0x1234, data)
out["packets64"] = [h(c) for c in msg.chunks(64)]
out["packets244"] = [h(c) for c in msg.chunks(244)]
out["ack"] = [h(c) for c in Message(0x28, 0xabcd, b"").chunks(64)]

# Elligator2
ins = [hashlib.sha256(bytes([i])).digest() for i in range(6)] + [b"\xff" * 32, b"\x00" * 32]
out["elligator"] = [(h(x), h(curve25519.elligator2(x))) for x in ins]

# CPace
hh = hashlib.sha256(b"handshake").digest()
a_priv = hashlib.sha256(b"a").digest()
b_priv = hashlib.sha256(b"b").digest()
gen = cpace._generator(prs=b"123456", ci=hh)
b_pub = curve25519.multiply(b_priv, gen)
r = cpace.cpace(prs=b"123456", ci=hh, b_pubkey=b_pub, _a_privkey=a_priv)
out["cpace"] = dict(hh=h(hh), a_priv=h(a_priv), b_pub=h(b_pub), gen_str=h(cpace._generator_string(prs=b"123456", ci=hh)),
                    gen=h(gen), a_pub=h(r.a_pubkey), shared=h(r.shared_secret),
                    shared_b=h(curve25519.multiply(b_priv, r.a_pubkey)))

# Noise XX com a chave estatica mascarada do aparelho (lado do aparelho feito a mao pela especificacao)
props = messages.ThpDeviceProperties(internal_model="T3W1", model_variant=0, protocol_version_major=2,
                                     protocol_version_minor=1, pairing_methods=[2, 1, 4, 3])
prologue = bytes.fromhex(enc(props))
host_e = hashlib.sha256(b"host e").digest()
host_s = hashlib.sha256(b"host s").digest()
dev_e = hashlib.sha256(b"dev e").digest()
dev_s = hashlib.sha256(b"dev s").digest()
noise = NoiseConnection.from_name(b"Noise_XX_25519_AESGCM_SHA256")
noise.set_as_initiator()
noise.set_keypair_from_private_bytes(Keypair.STATIC, host_s)
noise.set_keypair_from_private_bytes(Keypair.EPHEMERAL, host_e)
noise.set_prologue(prologue)
noise.start_handshake()
m1 = noise.write_message(b"\x01")

def X(a, b): return curve25519.multiply(a, b)
def pub(a): return curve25519.get_public_key(a)
def hk(ck, ikm):
    t = hmac.new(ck, ikm, hashlib.sha256).digest()
    o1 = hmac.new(t, b"\x01", hashlib.sha256).digest()
    o2 = hmac.new(t, o1 + b"\x02", hashlib.sha256).digest()
    return o1, o2
def sha(*xs): return hashlib.sha256(b"".join(xs)).digest()
iv = lambda n: b"\x00" * 4 + n.to_bytes(8, "big")
name = b"Noise_XX_25519_AESGCM_SHA256\x00\x00\x00\x00"
hst = sha(name, prologue)
host_e_pub = m1[:32]
hst = sha(hst, host_e_pub)
hst = sha(hst, b"\x01")
dev_e_pub = pub(dev_e)
dev_s_pub = pub(dev_s)
hst = sha(hst, dev_e_pub)
ck, k = hk(name, X(dev_e, host_e_pub))
mask = sha(dev_s_pub, dev_e_pub)
masked = X(mask, dev_s_pub)
enc_s = AESGCM(k).encrypt(iv(0), masked, hst)
hst = sha(hst, enc_s)
ck, k = hk(ck, X(mask, X(dev_s, host_e_pub)))
tag = AESGCM(k).encrypt(iv(0), b"", hst)
hst = sha(hst, tag)
m2 = dev_e_pub + enc_s + tag
assert noise.read_message(m2) == b""
cred = b"\x0a\x05hello"
payload3 = bytes.fromhex(enc(messages.ThpHandshakeCompletionReqNoisePayload(host_pairing_credential=cred)))
m3 = noise.write_message(payload3)
hh_host = noise.get_handshake_hash()
# lado do aparelho le a terceira
enc_hs = m3[:48]
host_s_pub = AESGCM(k).decrypt(iv(1), enc_hs, hst)
assert host_s_pub == pub(host_s)
hst = sha(hst, enc_hs)
ck, k = hk(ck, X(dev_e, host_s_pub))
p3 = AESGCM(k).decrypt(iv(0), m3[48:], hst)
assert p3 == payload3
hst = sha(hst, m3[48:])
assert hst == hh_host
k_req, k_resp = hk(ck, b"")
state = AESGCM(k_resp).encrypt(iv(0), b"\x00", b"")
reply = AESGCM(k_resp).encrypt(iv(1), b"\x00\x00\x02resposta", b"")
host_ct = noise.encrypt(b"\x01\x00\x37oi")  # nonce 0 do lado do host
assert AESGCM(k_req).decrypt(iv(0), host_ct, b"") == b"\x01\x00\x37oi"
out["noise"] = dict(prologue=h(prologue), host_e=h(host_e), host_s=h(host_s), m1=h(m1), m2=h(m2), m3=h(m3), payload3=h(payload3),
                    hh=h(hh_host), state=h(state), reply=h(reply), host_ct=h(host_ct), dev_s_pub=h(dev_s_pub), dev_e_pub=h(dev_e_pub), masked=h(masked))

# Codigo do pareamento
secret = hashlib.sha256(b"secret").digest()[:16]
chal = hashlib.sha256(b"chal").digest()[:16]
s = hashlib.sha256(bytes([2]) + hh + secret + chal).digest()
out["code"] = dict(hh=h(hh), secret=h(secret), chal=h(chal), code=f"{int.from_bytes(s, 'big') % 1000000:06}")

# Protobuf
H = 0x80000000
out["proto_enc"] = {
    "pairingRequest": enc(messages.ThpPairingRequest(host_name="iPhone", app_name="Escalibur Wallet")),
    "selectMethod": enc(messages.ThpSelectMethod(selected_pairing_method=2)),
    "challenge": enc(messages.ThpCodeEntryChallenge(challenge=bytes(range(16)))),
    "hostTag": enc(messages.ThpCodeEntryCpaceHostTag(cpace_host_public_key=bytes(range(32)), tag=bytes(range(32, 64)))),
    "credentialRequest": enc(messages.ThpCredentialRequest(host_static_public_key=bytes(range(32)), autoconnect=False)),
    "endRequest": enc(messages.ThpEndRequest()),
    "createSession": enc(messages.ThpCreateNewSession()),
    "createSessionOnDevice": enc(messages.ThpCreateNewSession(on_device=True)),
    "getAddress": enc(messages.GetAddress(address_n=[H | 84, H, H, 0, 0], coin_name="Bitcoin", show_display=True, script_type=messages.InputScriptType.SPENDWITNESS)),
    "getPublicKey": enc(messages.GetPublicKey(address_n=[H | 84, H, H], coin_name="Bitcoin", show_display=False, script_type=messages.InputScriptType.SPENDWITNESS)),
    "ethGetAddress": enc(messages.EthereumGetAddress(address_n=[H | 44, H | 60, H, 0, 0], show_display=False)),
    "ethGetPublicKey": enc(messages.EthereumGetPublicKey(address_n=[H | 44, H | 60, H, 0], show_display=False)),
    "completionPayloadEmpty": enc(messages.ThpHandshakeCompletionReqNoisePayload()),
    "completionPayload": enc(messages.ThpHandshakeCompletionReqNoisePayload(host_pairing_credential=cred)),
}
node = messages.HDNodeType(depth=3, fingerprint=0x12345678, child_num=H, chain_code=bytes(range(32)), public_key=b"\x02" + bytes(range(32)))
out["proto_dec"] = {
    "props": enc(props),
    "features": enc(messages.Features(vendor="escaliburwallet.com", major_version=2, minor_version=13, patch_version=1,
                                      device_id="ABCDEF", pin_protection=False, passphrase_protection=False, label="SLIP-0014",
                                      initialized=True, unlocked=True, model="Escalibur", internal_model="T3W1",
                                      passphrase_always_on_device=True)),
    "publicKey": enc(messages.PublicKey(node=node, xpub="xpub-teste", root_fingerprint=0xdeadbeef)),
    "buttonRequest": enc(messages.ButtonRequest(code=messages.ButtonRequestType.Address, pages=2, name="show_address")),
    "failure": enc(messages.Failure(code=messages.FailureType.DataError, message="Passphrase must be entered on the device")),
    "credentialResponse": enc(messages.ThpCredentialResponse(trezor_static_public_key=bytes(range(32)), credential=cred)),
}
import json
print(json.dumps(out, indent=1))
