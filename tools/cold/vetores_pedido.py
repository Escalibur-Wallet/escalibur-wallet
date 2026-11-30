"""Os vetores do montador do pedido completo (Kit/Tests/EscaliburColdTests/ColdOrderTests.swift): as mensagens que o
trezorlib do repositorio do firmware mandaria ao aparelho para a mesma transacao, uma por pergunta, montadas como o
`btc.sign_tx` e o `ethereum.sign_tx_eip1559` montam (TxAck com TransactionType, int_to_big_endian...). Rodar com o
Python do firmware: `source ~/projects/escalibur-cold/env.sh && python -I tools/cold/vetores_pedido.py`. Nao toca em
aparelho nem em emulador; os valores sao fixos e iguais aos do teste em Swift."""
import io
import json

from trezorlib import messages, protobuf
from trezorlib.ethereum import int_to_big_endian


def enc(m):
    b = io.BytesIO()
    protobuf.dump_message(b, m)
    return b.getvalue().hex()


H = 0x80000000
G = bytes.fromhex("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")

# A transacao anterior: 1 entrada, 2 saidas (a segunda e a nossa, 100000 sat).
prev_in_hash = bytes([0x11] * 32)  # ordem da serializacao; o trezorlib usa a ordem do explorador
prev_outputs = [
    (12345, bytes.fromhex("76a914" + "09" * 20 + "88ac")),
    (100000, bytes.fromhex("0014" + "22" * 20)),
]


def ser_prev():
    def cs(n):
        return bytes([n])
    out = (2).to_bytes(4, "little") + cs(1)
    out += prev_in_hash + (0).to_bytes(4, "little") + cs(1) + b"\x51" + (0xFFFFFFFF).to_bytes(4, "little")
    out += cs(len(prev_outputs))
    for v, s in prev_outputs:
        out += v.to_bytes(8, "little") + cs(len(s)) + s
    out += (0).to_bytes(4, "little")
    return out


import hashlib

prev_raw = ser_prev()
prev_txid = hashlib.sha256(hashlib.sha256(prev_raw).digest()).digest()[::-1]  # ordem do explorador

inp = messages.TxInputType(
    address_n=[H | 84, H | 0, H | 0, 0, 0],
    prev_hash=prev_txid,
    prev_index=1,
    amount=100000,
    script_type=messages.InputScriptType.SPENDWITNESS,
    sequence=0xFFFFFFFD,
)
change = messages.TxOutputType(address_n=[H | 84, H | 0, H | 0, 1, 0], amount=49000, script_type=messages.OutputScriptType.PAYTOWITNESS)
dest = messages.TxOutputType(address="bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", amount=50000,
                             script_type=messages.OutputScriptType.PAYTOADDRESS)

out = {}
out["prev_raw"] = prev_raw.hex()
out["prev_txid"] = prev_txid.hex()
out["sign_tx"] = enc(messages.SignTx(outputs_count=2, inputs_count=1, coin_name="Bitcoin", version=2, lock_time=968620))
out["input0"] = enc(messages.TxAck(tx=messages.TransactionType(inputs=[inp])))
out["output0"] = enc(messages.TxAck(tx=messages.TransactionType(outputs=[change])))
out["output1"] = enc(messages.TxAck(tx=messages.TransactionType(outputs=[dest])))
out["meta"] = enc(messages.TxAck(tx=messages.TransactionType(version=2, lock_time=0, inputs_cnt=1, outputs_cnt=2, extra_data_len=0)))
out["prev_input0"] = enc(messages.TxAck(tx=messages.TransactionType(inputs=[messages.TxInputType(
    prev_hash=prev_in_hash[::-1], prev_index=0, script_sig=b"\x51", sequence=0xFFFFFFFF)])))
out["prev_output0"] = enc(messages.TxAck(tx=messages.TransactionType(bin_outputs=[messages.TxOutputBinType(amount=12345, script_pubkey=prev_outputs[0][1])])))
out["prev_output1"] = enc(messages.TxAck(tx=messages.TransactionType(bin_outputs=[messages.TxOutputBinType(amount=100000, script_pubkey=prev_outputs[1][1])])))

# EVM, EIP-1559: 1500 bytes de dados (o primeiro pedaco de 1024 na abertura).
data = bytes(i % 251 for i in range(1500))
out["evm_data"] = data.hex()
out["eip1559"] = enc(messages.EthereumSignTxEIP1559(
    address_n=[H | 44, H | 60, H | 0, 0, 0],
    nonce=int_to_big_endian(7),
    gas_limit=int_to_big_endian(90000),
    value=int_to_big_endian(10**15),
    to="0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
    chain_id=8453,
    max_gas_fee=int_to_big_endian(2 * 10**9),
    max_priority_fee=int_to_big_endian(10**8),
    data_length=len(data),
    data_initial_chunk=data[:1024],
))
out["eip1559_ack"] = enc(messages.EthereumTxAck(data_chunk=data[1024:]))
out["legacy"] = enc(messages.EthereumSignTx(
    address_n=[H | 44, H | 60, H | 0, 0, 0],
    nonce=int_to_big_endian(0),
    gas_price=int_to_big_endian(3 * 10**9),
    gas_limit=int_to_big_endian(21000),
    value=int_to_big_endian(5 * 10**16),
    to="0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
    chain_id=56,
    data_length=0,
    data_initial_chunk=b"",
))
# A anterior do vetor btc_segwit do PEDIDO-FORMATO (testnet, b36780ce...), crua e sem witness, do tx_cache dos testes do
# firmware: o montador em Swift monta o mesmo pacote a partir dela.
out["formato_anterior"] = (
    "0100000001e5af569cb6720e4a0c86b1b58de522cf4615e5045992388e84f8eae0022d8e33010000006a47304402202b09991327f3734d1a50ff8ce1df2f57"
    "d19c97009a65f24a26828ce717f8df6302205d653b0f704cd8162e467b6c465496d2b94d04eeeb51d34ad4679bbf01b8a4a0012103685ff9491738f67ae75d0a"
    "0c2b9f8527df44d9add4fa23bd5f3cdb66b8a36876fdffffff02a086010000000000160014ec871ec494e095efd8c3dcfd8b1fe1529a822d9dba5d100000000000"
    "1976a914c6f2998ea98ce79b750288124ec2b381a8f1745688ac00000000"
)
print(json.dumps(out, indent=1))

# Solana (PEDIDO-FORMATO 4.4): o pacote inteiro, pela referencia do formato (tools/pedido_lib.py), para uma transferencia
# legada de 0,01 SOL da conta da frase de teste (m/44'/501'/0'/0') para 22..22, blockhash 33..33.
import sys as _sys
from pathlib import Path as _Path
_sys.path.insert(0, str(_Path.home() / "projects/escalibur-cold/tools"))
import pedido_lib as _L  # noqa: E402
from trezorlib.tools import b58decode as _b58  # noqa: E402

_de = _b58("14CCvQzQzHCVgZM3j9soPnXuJXh1RmCfwLVUcdfbZVBS")
_msg = bytes([1, 0, 1, 3]) + _de + bytes([0x22] * 32) + bytes(32) + bytes([0x33] * 32) + bytes([1, 2, 2, 0, 1, 12]) \
    + (2).to_bytes(4, "little") + (10_000_000).to_bytes(8, "little")
_pac = _L.montar_simples(1, "solana", messages.SolanaSignTx(address_n=[H | 44, H | 501, H | 0, H | 0], serialized_tx=_msg, chunkify=False))
print(json.dumps({"solana_mensagem": _msg.hex(), "solana_pacote": _pac.hex()}))
