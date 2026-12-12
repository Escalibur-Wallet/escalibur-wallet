#!/usr/bin/env python3
"""As chaves de API do app fora do repositorio (pedido do dono, 29/11/2026: nenhuma chave nossa visivel no codigo).

As chaves moram so neste Mac, em ~/.config/escalibur/segredos.json (permissao 600); as variaveis de ambiente
ESCALIBUR_ONEINCH_KEY e ESCALIBUR_ALCHEMY_KEY, se existirem, valem por cima do arquivo. Os builds de loja saem deste Mac
(tools/arquivar.sh e tools/android/gerar-aab.sh, com --exigir). O workflow de release na nuvem nao tem as chaves nem
roda este script, por desenho: o archive montado la sai sem elas (o app roda sem Alchemy). Antes de compilar, este
script grava o arquivo das chaves nas pastas que o app leva (ignoradas pelo git, so o LEIAME e versionado):
App/EscaliburWallet/Resources/Segredos/segredos.json e Android/app/src/main/assets/segredos/segredos.json. Cada chave vai
embaralhada (XOR com bytes sorteados a cada gravacao): nem o repositorio nem o pacote do app tem a chave em texto puro.
Quem desmontar o app ainda acha a chave; ela so da a cota de leitura da 1inch e da Alchemy, nunca fundos ou dados.

Vao so as chaves que esta versao usa (NO_APP): a de um servico desligado no app fica fora do pacote, mesmo que more no
arquivo deste Mac ou no ambiente (pentest de 29/11/2026, B5).

    tools/segredos.py --gravar RAIZ    grava nas duas pastas (sem chave, apaga: o app roda sem elas)
    tools/segredos.py --exigir RAIZ    o mesmo, e falha se faltar alguma das chaves de NO_APP (builds de loja)
"""
import json, os, re, sys
from pathlib import Path

NOMES = {"oneinch": "ESCALIBUR_ONEINCH_KEY", "alchemy": "ESCALIBUR_ALCHEMY_KEY"}
# As chaves que esta versao leva no app, e as unicas que o --exigir cobra. A "oneinch" esta aqui com
# OneInchProtocol.enabled (Kit/Sources/EscaliburChains/Trade/OneInchProtocol.swift) ligado. Se a 1inch for desligada de
# novo, a "oneinch" continua nesta lista ate vencer toda ordem assinada por uma versao publicada (365 dias depois da
# ultima): a lista de ordens abertas e a busca da ordem para o cancelamento na rede ainda perguntam a api.1inch.com, e sem a
# chave a ordem assinada fora deste aparelho sumiria da lista (revisao de seguranca de 07/12/2026).
NO_APP = ("alchemy", "oneinch")
FORMATO = re.compile(r"^[A-Za-z0-9_-]{16,80}$")
DESTINOS = ("App/EscaliburWallet/Resources/Segredos/segredos.json", "Android/app/src/main/assets/segredos/segredos.json")


def ler() -> dict:
    chaves = {}
    arquivo = Path.home() / ".config/escalibur/segredos.json"
    if arquivo.is_file():
        if arquivo.stat().st_mode & 0o077:
            sys.exit(f"{arquivo} legivel por outros usuarios: chmod 600")
        chaves.update(json.loads(arquivo.read_text()))
    for nome, variavel in NOMES.items():
        if os.environ.get(variavel):
            chaves[nome] = os.environ[variavel]
    for nome, valor in chaves.items():
        if nome not in NOMES:
            sys.exit(f"chave {nome!r} fora do formato esperado")
    # So as que vao no app: a de fora nao e gravada nem conferida.
    chaves = {nome: valor for nome, valor in chaves.items() if nome in NO_APP}
    for nome, valor in chaves.items():
        if not isinstance(valor, str) or not FORMATO.match(valor):
            sys.exit(f"chave {nome!r} fora do formato esperado")
    return chaves


def embaralhar(valor: str) -> dict:
    dados = valor.encode()
    pad = os.urandom(len(dados))
    return {"pad": pad.hex(), "cifra": bytes(a ^ b for a, b in zip(dados, pad)).hex()}


def main() -> None:
    if len(sys.argv) != 3 or sys.argv[1] not in ("--gravar", "--exigir"):
        sys.exit(__doc__)
    raiz = Path(sys.argv[2])
    chaves = ler()
    if sys.argv[1] == "--exigir" and set(chaves) != set(NO_APP):
        sys.exit("faltam chaves para o build de loja: " + ", ".join(sorted(set(NO_APP) - set(chaves))))
    for destino in DESTINOS:
        caminho = raiz / destino
        if not chaves:
            caminho.unlink(missing_ok=True)
            continue
        caminho.parent.mkdir(parents=True, exist_ok=True)
        caminho.write_text(json.dumps({nome: embaralhar(valor) for nome, valor in sorted(chaves.items())}))
        os.chmod(caminho, 0o600)
    print("chaves gravadas: " + ", ".join(sorted(chaves)) if chaves else "sem chaves: o app roda sem " + " e sem ".join(NO_APP))


main()
