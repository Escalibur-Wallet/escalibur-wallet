#!/usr/bin/env python3
"""Gera o site da Escalibur Wallet (GitHub Pages: escalibur-wallet.github.io).

    python3 tools/gerar-site.py build/site      o site inteiro, estatico
    python3 tools/gerar-site.py --contagem      "redes N tokens M", para o verificar.sh

O que o site mostra sai do repositorio no build, nunca digitado a mao (tools/gerador_site):
- as redes de Chain.swift e os tokens de TokenRegistry.swift, com os logos do app;
- a versao de project.yml e as novidades do historico da main;
- a auditoria: as verificacoes do tools/verificar.sh, os hosts do hosts.lock, as
  dependencias dos *.lock, o commit publicado, o estado do CI (SITE_CI, do workflow) e
  os arquivos que assinam e guardam as chaves, linha a linha;
- suporte, privacidade e termos dos mesmos arquivos que o app mostra
  (`Resources/Legal/*.md`), lidos pela mesma regra de `LegalDocument.parse`: `#` titulo,
  `##` secao, `- ` item, linha em branco separa paragrafo, `<!--` e nota interna que
  nunca aparece. As URLs /suporte/, /privacidade/ e /termos/ estao cadastradas na App
  Store Connect e nao mudam.

As telas do app em video vem de site/midia (tools/gravar-site/gravar.sh). So biblioteca
padrao. Nenhuma fonte, script ou imagem de fora: a Content Security Policy de cada
pagina so deixa carregar o que vem do proprio site (a fonte Inter de site/fontes, o
site.js, as moedas 3D do moedas3d.js e o /precos.json do Mercado ao vivo), e os scripts
sao opcionais: sem eles tudo continua legivel.

Precos: com SITE_PRECOS=1 (o tools/publicar-site.sh liga), o gerador tira no CoinGecko o
retrato dos precos e grava em /precos.json; no dominio, o Worker (tools/site-cloudflare)
responde ao vivo no mesmo caminho. Sem a variavel (verificar.sh, CI), o retrato sai sem
precos e nada e buscado na rede.
"""

import hashlib
import html
import json
import os
import re
import shutil
import struct
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# Sem __pycache__ dentro de tools/: o gerador roda no verificar.sh de todo mundo.
sys.dont_write_bytecode = True
sys.path.append(str(Path(__file__).resolve().parent))

from gerador_site import acentos, codigo, dados, paginas, png  # noqa: E402

RAIZ = dados.RAIZ
LEGAL = RAIZ / "App/EscaliburWallet/Resources/Legal"
SITE = RAIZ / "site"
ICONE = RAIZ / "App/EscaliburWallet/Resources/Assets.xcassets/AppIcon.appiconset/wallet-1024.png"

# O dia do lancamento: o link do app na App Store (https://apps.apple.com/br/app/...id123).
# Enquanto for None, o selo da Apple leva ao TestFlight publico (TESTFLIGHT_URL) e o site
# diz que no iPhone e pelo TestFlight. Trocar aqui e so aqui.
APP_STORE_URL = None
# Enquanto APP_STORE_URL for None, o selo da Apple leva ao TestFlight publico (pedido do
# dono, 30/11/2026). Com o link da loja, o TestFlight deixa de ser usado.
TESTFLIGHT_URL = "https://testflight.apple.com/join/NhEXg5n8"
# O app Android na Google Play (publicado em 28/10/2026): o selo do Google Play leva a ele.
PLAY_STORE_URL = "https://play.google.com/store/apps/details?id=app.escalibur.wallet"

# Paginas de texto: (fonte, pasta de saida, rotulo, descricao, sobretitulo).
TEXTOS = [
    (LEGAL / "privacidade.md", "privacidade", "Política de privacidade", "O que a Escalibur Wallet guarda, onde guarda e com quem fala.", "Legal"),
    (LEGAL / "termos.md", "termos", "Termos de uso", "Os termos de uso da Escalibur Wallet, a carteira cripto self-custody para iPhone e Android.", "Legal"),
    # A do app Android, do mesmo arquivo que ele mostra: a URL cadastrada na Google Play.
    (RAIZ / "Android/app/src/main/assets/legal/privacidade.md", "privacidade/android", "Política de privacidade no Android",
     "O que a Escalibur Wallet para Android guarda, onde guarda e com quem fala.", "Legal"),
]

EMAIL = re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")
LINK = re.compile(r"\[([^\]]+)\]\((https://[^)\s]+)\)")
NEGRITO = re.compile(r"\*\*(.+?)\*\*")
CODIGO = re.compile(r"`([^`]+)`")


def blocos(texto):
    """A mesma leitura de `LegalDocument.parse`, com o titulo guardado."""
    titulo, saida, paragrafo, em_nota = None, [], [], False

    def fecha():
        if paragrafo:
            saida.append(("p", " ".join(paragrafo)))
            paragrafo.clear()

    for bruta in texto.split("\n"):
        linha = bruta.strip()
        if em_nota:
            em_nota = "-->" not in linha
            continue
        if not linha:
            fecha()
        elif linha.startswith("<!--"):
            em_nota = "-->" not in linha
        elif linha.startswith("# "):
            fecha()
            titulo = linha[2:]
        elif linha.startswith("## "):
            fecha()
            saida.append(("h2", linha[3:]))
        elif linha.startswith("- "):
            fecha()
            saida.append(("li", linha[2:]))
        else:
            paragrafo.append(linha)
    fecha()
    return titulo, saida


def inline(texto):
    """Negrito, codigo, link https e e-mail. Todo o resto sai escapado."""
    partes, ultimo = [], 0
    for achado in LINK.finditer(texto):
        partes.append(inline_simples(texto[ultimo:achado.start()]))
        partes.append(f'<a href="{html.escape(achado.group(2))}">{inline_simples(achado.group(1))}</a>')
        ultimo = achado.end()
    partes.append(inline_simples(texto[ultimo:]))
    return "".join(partes)


def inline_simples(texto):
    seguro = html.escape(texto, quote=False)
    seguro = NEGRITO.sub(r"<strong>\1</strong>", seguro)
    seguro = CODIGO.sub(r"<code>\1</code>", seguro)
    return EMAIL.sub(lambda m: f'<a href="mailto:{m.group(0)}">{m.group(0)}</a>', seguro)


def corpo(itens):
    linhas, em_lista = [], False
    for tipo, texto in itens:
        if tipo == "li" and not em_lista:
            linhas.append("<ul>")
            em_lista = True
        if tipo != "li" and em_lista:
            linhas.append("</ul>")
            em_lista = False
        tag = {"p": "p", "h2": "h2", "li": "li"}[tipo]
        linhas.append(f"<{tag}>{inline(texto)}</{tag}>")
    if em_lista:
        linhas.append("</ul>")
    return "\n".join(linhas)


# So apaga a pasta de saida que este script criou (pentest de 14/10/2026, B7: com
# `gerar-site.py .` o rmtree levava a copia de trabalho inteira, .git incluido).
MARCA = ".gerado-por-gerar-site"


def preparar(saida):
    saida = saida.resolve()
    if saida in (RAIZ, SITE) or RAIZ.is_relative_to(saida) or saida.is_relative_to(SITE) or saida.is_relative_to(LEGAL):
        sys.exit(f"pasta de saida recusada: {saida}")
    if saida.exists():
        if not (saida / MARCA).is_file():
            sys.exit(f"{saida} ja existe e nao foi criada por este script; escolha outra pasta")
        shutil.rmtree(saida)
    saida.mkdir(parents=True)
    (saida / MARCA).write_text("")
    return saida


def gravar(saida, rota, conteudo):
    destino = saida / rota if rota else saida
    destino.mkdir(parents=True, exist_ok=True)
    (destino / "index.html").write_text(conteudo, encoding="utf-8")


def base_de(rota):
    return "../" * (rota.count("/") + 1) if rota else "./"


# MARK: Imagens


CACHE = RAIZ / "build/cache-site"


def reduzido(bruto, lado):
    """`png.reduzir` com cache em build/cache-site, pelo SHA-256 do original: reduzir em
    Python puro leva segundos, e o mesmo logo nao muda de um build para outro."""
    chave = CACHE / f"{hashlib.sha256(bruto).hexdigest()}-{lado}.png"
    if chave.is_file():
        return chave.read_bytes()
    resultado = png.reduzir(bruto, lado)
    if resultado is None:
        return None
    try:
        CACHE.mkdir(parents=True, exist_ok=True)
        chave.write_bytes(resultado[0])
    except OSError:
        pass
    return resultado[0]


def preparar_logos(saida, redes, tokens):
    """Os logos que o site usa, do catalogo do app, reduzidos para 96 px ou mais (48 pt
    em tela de densidade 2). JPEG vai como esta: ja e pequeno."""
    nomes = set()
    for rede in redes:
        nomes.update({f"rede-{rede['id']}", f"logo-{rede['gecko']}"})
    for token in tokens:
        nomes.add(f"logo-{token['gecko']}")
    nomes.update(f"logo-{gecko}" for gecko, _ in paginas.MOEDAS_ABERTURA)
    # A vitrine "Todas as moedas" mostra o catalogo inteiro do app.
    nomes.update(p.name.removesuffix(".imageset") for p in dados.LOGOS.glob("logo-*.imageset"))
    pasta = saida / "logos"
    pasta.mkdir()
    mapa = {}
    for nome in sorted(nomes):
        origem = dados.arquivo_de_logo(nome)
        if origem is None:
            continue
        bruto = origem.read_bytes()
        extensao = origem.suffix.lower()
        if extensao == ".png":
            bruto = reduzido(bruto, 96) or bruto
        elif extensao not in (".jpg", ".jpeg"):
            continue
        (pasta / f"{nome}{extensao}").write_bytes(bruto)
        mapa[nome] = f"logos/{nome}{extensao}"
    return mapa


def preparar_icones(saida):
    original = ICONE.read_bytes()
    for lado in (64, 180, 256):
        (saida / f"icone-{lado}.png").write_bytes(reduzido(original, lado) or original)
    # O /favicon.ico que buscadores e navegadores pedem sem olhar a pagina: um ICO com o PNG de
    # 48 px dentro (cabecalho de 6 bytes, uma entrada de 16 e o PNG).
    png48 = (saida / "icone-48.png").read_bytes()
    entrada = struct.pack("<BBBBHHII", 48, 48, 0, 0, 1, 32, len(png48), 6 + 16)
    (saida / "favicon.ico").write_bytes(struct.pack("<HHH", 0, 1, 1) + entrada + png48)
    # O nome antigo, para quem ja apontava para ele.
    shutil.copyfile(saida / "icone-256.png", saida / "icone.png")


# MARK: Contexto


def auditorias():
    saida = []
    for caminho in sorted((RAIZ / "docs").glob("auditoria-*.md"), key=lambda p: int(re.sub(r"\D", "", p.stem) or 0)):
        texto = caminho.read_text(encoding="utf-8")
        titulo = re.search(r"^# (.+)$", texto, re.M)
        saida.append({"titulo": acentos.sem_travessao(titulo.group(1)) if titulo else caminho.stem,
                      "caminho": f"docs/{caminho.name}"})
    return list(reversed(saida))


def arquivos_chave():
    info = {}
    for _, slug, _, caminho in paginas.ARQUIVOS_CHAVE:
        arquivo = RAIZ / caminho
        if not arquivo.is_file():
            sys.exit(f"gerar-site: arquivo-chave sumiu: {caminho} (atualize ARQUIVOS_CHAVE em tools/gerador_site/paginas.py)")
        fonte = arquivo.read_text(encoding="utf-8")
        resumo = acentos.acentuar(codigo.resumo(fonte))
        curto = re.split(r"(?<=[.:])\s", resumo, maxsplit=1)[0]
        if len(curto) > 150:
            curto = curto[:147].rsplit(" ", 1)[0] + "…"
        info[slug] = {"fonte": fonte, "linhas": fonte.count("\n") + (0 if fonte.endswith("\n") else 1),
                      "digesto": paginas.digesto(fonte), "resumo": resumo, "resumo_curto": curto}
    return info


def contar_testes():
    total = 0
    for arquivo in (RAIZ / "Kit/Tests").rglob("*.swift"):
        total += len(re.findall(r"^\s*@Test\b", arquivo.read_text(encoding="utf-8"), re.M))
    return total


def contexto(saida=None):
    redes, tokens = dados.redes(), dados.tokens()
    travas = dados.travas()
    verificacoes = dados.verificacoes()
    app_store_id = None
    if APP_STORE_URL:
        achado = re.search(r"id(\d+)", APP_STORE_URL)
        app_store_id = achado.group(1) if achado else None
    ctx = {
        "versao": dados.versao(), "redes": redes, "tokens": tokens, "commit": dados.commit_atual(),
        "ci": dados.estado_ci(), "notas": dados.notas_das_versoes(), "hosts": dados.hosts(),
        "grupos_hosts": dados.grupos_de_hosts(), "travas": travas, "verificacoes": verificacoes,
        "n_verificacoes": sum(len(s["itens"]) for s in verificacoes),
        "n_travados": sum(len(t["arquivos"]) for t in travas if t["origem"]),
        "n_testes": contar_testes(), "auditorias": auditorias(), "arquivos_chave": arquivos_chave(),
        "conjuntos_logo": dados.conjuntos_de_logo(), "logos": {},
        "app_store_url": APP_STORE_URL, "app_store_id": app_store_id, "play_store_url": PLAY_STORE_URL,
        "testflight_url": TESTFLIGHT_URL,
        "tem_imagem_og": (SITE / "compartilhar.jpg").is_file(),
    }
    if saida is not None:
        ctx["logos"] = preparar_logos(saida, redes, tokens)
    return ctx


# MARK: Saida


def copiar_estaticos(saida):
    # versoes.json: a lista de versoes assinada (tools/versoes/versoes.swift), que o app confere.
    # icone-48 e icone-96: o tamanho exato que a busca do Google pede (multiplo de 48), que a
    # reducao pela metade nao alcanca; tirados do wallet-1024.png pelo sips.
    for nome in ("estilo.css", "site.js", "moedas3d.js", "marca-ok.svg", "compartilhar.jpg", "versoes.json",
                 "icone-48.png", "icone-96.png"):
        if (SITE / nome).is_file():
            shutil.copyfile(SITE / nome, saida / nome)
    for pasta in ("midia", "selos", "fontes"):
        if (SITE / pasta).is_dir():
            shutil.copytree(SITE / pasta, saida / pasta)
    # O link universal da Escalibur Cold (decisao do dono, 29/11/2026): o iPhone le este arquivo em
    # /.well-known/apple-app-site-association, sem extensao e sem redirecionamento; o Worker manda como
    # application/json. So o caminho /cold/abrir (com ou sem a barra no fim) abre o app, o unico em que ele age (pentest de
    # 29/11/2026, B4); o resto do site abre no Safari.
    if (SITE / "apple-app-site-association.json").is_file():
        (saida / ".well-known").mkdir(exist_ok=True)
        shutil.copyfile(SITE / "apple-app-site-association.json", saida / ".well-known" / "apple-app-site-association")
    (saida / ".nojekyll").write_text("")


def palavras_bip39(saida):
    """As listas BIP-39 de alfabeto latino (as mesmas do app: ingles, portugues, espanhol,
    frances, italiano e tcheco; o site.js tira os acentos antes de comparar), para a pagina de
    suporte avisar de uma frase colada no chamado. So nessa pagina, num arquivo proprio."""
    pasta = RAIZ / "Kit/Sources/EscaliburCore/Resources/Wordlists"
    palavras = []
    for idioma in ("english", "portuguese", "spanish", "french", "italian", "czech"):
        caminho = pasta / f"{idioma}.txt"
        if caminho.is_file():
            palavras += [p.strip() for p in caminho.read_text(encoding="utf-8").split() if p.strip()]
    texto = " ".join(sorted(set(palavras)))
    (saida / "palavras-bip39.js").write_text(
        "// As palavras BIP-39 de alfabeto latino: o suporte avisa de uma frase colada no chamado.\n"
        f'window.PALAVRAS_BIP39 = "{texto}".split(" ");\n', encoding="utf-8")


# MARK: Precos (o retrato da publicacao)

COINGECKO = "https://api.coingecko.com/api/v3"
PAPRIKA = "https://api.coinpaprika.com/v1"
CACHE_PRECOS = CACHE / "precos.json"


def _buscar_json(url):
    pedido = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "escaliburwallet.com (site)"})
    with urllib.request.urlopen(pedido, timeout=15) as resposta:
        return json.loads(resposta.read().decode("utf-8"))


def _redondo(valor, digitos=6):
    if valor is None:
        return None
    return float(f"{valor:.{digitos}g}")


def _amostra(pontos, quantos=56):
    if not pontos:
        return []
    if len(pontos) <= quantos:
        return [_redondo(p) for p in pontos]
    passo = (len(pontos) - 1) / (quantos - 1)
    return [_redondo(pontos[round(i * passo)]) for i in range(quantos)]


def retrato_de_precos(ids, vitrine):
    """Os precos da hora da publicacao, para a pagina mostrar quando o /precos.json do Worker
    nao responde e no endereco antigo, que nao tem Worker. So com SITE_PRECOS=1 (o
    tools/publicar-site.sh liga): o verificar.sh e o CI geram o site sem rede, e ai o retrato
    sai sem precos, com os ids que o Worker le."""
    # Em dolar so (pedido do dono, 23/10/2026). `paprika`: o id de cada moeda no CoinPaprika, a
    # segunda fonte do Worker, pela mesma tabela do app.
    retrato = {"hora": None, "ao_vivo": False, "fonte": "CoinGecko", "ids": ids, "vitrine": vitrine, "moedas": {},
               "paprika": dados.ids_paprika(ids), "linha_hora": None}
    if os.environ.get("SITE_PRECOS") != "1":
        return retrato
    try:
        if CACHE_PRECOS.is_file() and time.time() - CACHE_PRECOS.stat().st_mtime < 600:
            guardado = json.loads(CACHE_PRECOS.read_text(encoding="utf-8"))
            if guardado.get("ids") == ids and "paprika" in guardado:
                return guardado
        mercado = _buscar_json(f"{COINGECKO}/coins/markets?" + urllib.parse.urlencode(
            {"vs_currency": "usd", "ids": ",".join(vitrine), "sparkline": "true", "price_change_percentage": "24h"}))
        simples = _buscar_json(f"{COINGECKO}/simple/price?" + urllib.parse.urlencode(
            {"ids": ",".join(ids), "vs_currencies": "usd", "include_24hr_change": "true"}))
        if not isinstance(mercado, list) or not isinstance(simples, dict):
            raise ValueError("resposta inesperada")
    except Exception as erro:  # sem rede, limite da API: a reserva do CoinPaprika, como no Worker
        print(f"gerar-site: CoinGecko fora do ar ({erro}); tentando o CoinPaprika", file=sys.stderr)
        return retrato_do_paprika(retrato)
    linhas = {m["id"]: _amostra((m.get("sparkline_in_7d") or {}).get("price") or []) for m in mercado if isinstance(m, dict)}
    for gecko in ids:
        dado = simples.get(gecko) or {}
        if dado.get("usd") is None:
            continue
        retrato["moedas"][gecko] = {
            "usd": _redondo(dado.get("usd"), 8), "var": _redondo(dado.get("usd_24h_change"), 4),
            "linha": linhas.get(gecko, []),
        }
    retrato["hora"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    retrato["linha_hora"] = retrato["hora"]
    try:
        CACHE.mkdir(parents=True, exist_ok=True)
        CACHE_PRECOS.write_text(json.dumps(retrato), encoding="utf-8")
    except OSError:
        pass
    return retrato


def retrato_do_paprika(retrato):
    """A reserva: o preco e a variacao de 24 h do CoinPaprika, numa chamada so, sem a semana."""
    try:
        lista = _buscar_json(f"{PAPRIKA}/tickers?quotes=USD")
        por_id = {item.get("id"): item for item in lista if isinstance(item, dict)}
    except Exception as erro:
        print(f"gerar-site: CoinPaprika fora do ar ({erro}); o retrato sai sem precos", file=sys.stderr)
        return retrato
    for gecko, paprika in retrato["paprika"].items():
        usd = ((por_id.get(paprika) or {}).get("quotes") or {}).get("USD") or {}
        if usd.get("price") is not None:
            retrato["moedas"][gecko] = {"usd": _redondo(usd["price"], 8), "var": _redondo(usd.get("percent_change_24h"), 4), "linha": []}
    if retrato["moedas"]:
        retrato["hora"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        retrato["fonte"] = "CoinPaprika"
    return retrato


def mapa_do_site(saida, rotas, data):
    # A data da publicacao em cada pagina: o rodape de todas leva o commit, entao todas mudam juntas.
    quando = f"<lastmod>{paginas.data_iso(data)}</lastmod>" if data else ""
    urls = "".join(f"<url><loc>{paginas.SITE_URL}{r + '/' if r else ''}</loc>{quando}</url>" for r in rotas)
    (saida / "sitemap.xml").write_text(
        f'<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">{urls}</urlset>\n',
        encoding="utf-8")
    (saida / "robots.txt").write_text(f"User-agent: *\nAllow: /\nSitemap: {paginas.SITE_URL}sitemap.xml\n", encoding="utf-8")


def main():
    if sys.argv[1:] == ["--contagem"]:
        print(f"redes {len(dados.redes())} tokens {len(dados.tokens())}")
        return
    if len(sys.argv) != 2:
        sys.exit("uso: gerar-site.py <pasta de saida> | --contagem")
    saida = preparar(Path(sys.argv[1]))
    ctx = contexto(saida)
    rotas = []
    # O retrato dos precos: em /precos.json, o mesmo caminho que o Worker responde ao vivo.
    ctx["retrato"] = retrato_de_precos(paginas.ids_de_preco(ctx), paginas.VITRINE)
    (saida / "precos.json").write_text(json.dumps(ctx["retrato"], ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    def modelo(rota, arquivo, titulo, descricao, ativa=None):
        base = base_de(rota)
        texto = (SITE / arquivo).read_text(encoding="utf-8")
        corpo_html = paginas.preencher(ctx, base, texto, arquivo)
        gravar(saida, rota, paginas.moldura(ctx, base, rota, titulo, descricao, corpo_html, ativa))
        rotas.append(rota)

    modelo("", "inicio.html", "", "Carteira cripto self-custody (autocustódia) para Android e iPhone. As chaves ficam só no seu celular. "
           f"Envie, receba e troque em {len(ctx['redes'])} redes, sem conta e sem taxa da Escalibur.")
    modelo("seguranca", "seguranca.html", "Como a carteira protege a sua chave",
           "As camadas que trancam a chave da sua carteira na Escalibur Wallet, o custo de cada uma para quem ataca e onde cada uma termina.", "seguranca")

    gravar(saida, "auditoria", paginas.pagina_auditoria(ctx, "../"))
    rotas.append("auditoria")
    for _, slug, titulo, caminho in paginas.ARQUIVOS_CHAVE:
        rota = f"auditoria/codigo/{slug}"
        gravar(saida, rota, paginas.pagina_codigo(ctx, base_de(rota), slug, titulo, caminho))
        rotas.append(rota)
    gravar(saida, "redes", paginas.pagina_redes(ctx, "../"))
    gravar(saida, "novidades", paginas.pagina_novidades(ctx, "../"))
    rotas += ["redes", "novidades"]

    # Suporte: o questionario do app, com as duvidas do suporte.md.
    _, itens_suporte = blocos((SITE / "suporte.md").read_text(encoding="utf-8"))
    email = EMAIL.search((SITE / "suporte.md").read_text(encoding="utf-8")).group(0)
    gravar(saida, "suporte", paginas.pagina_suporte(ctx, "../", itens_suporte, email, inline))
    rotas.append("suporte")
    palavras_bip39(saida)

    for fonte, pasta, rotulo, descricao, sobretitulo in TEXTOS:
        titulo, itens = blocos(fonte.read_text(encoding="utf-8"))
        if not titulo:
            sys.exit(f"{fonte} sem titulo")
        ativa = pasta if pasta == "suporte" else None
        gravar(saida, pasta, paginas.pagina_de_texto(ctx, base_de(pasta), pasta, titulo, descricao, corpo(itens), ativa, sobretitulo, rotulo))
        rotas.append(pasta)

    (saida / "404.html").write_text(paginas.pagina_404(ctx), encoding="utf-8")
    copiar_estaticos(saida)
    preparar_icones(saida)
    mapa_do_site(saida, rotas, ctx["commit"]["data"])
    print(f"site em {saida}: {len(rotas)} paginas, {len(ctx['redes'])} redes, {len(ctx['tokens'])} tokens, "
          f"{len(ctx['notas'])} versoes nas novidades, {ctx['n_verificacoes']} verificacoes")


if __name__ == "__main__":
    main()
