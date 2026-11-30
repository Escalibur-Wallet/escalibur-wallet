#!/usr/bin/env python3
"""Os quatro icones do modo calculadora no Android, a partir da mesma composicao do gerar.swift do iOS.

Cada icone e adaptavel (108 dp): o fundo na cor do icone e a frente em vetor, com as quatro teclas em superelipse (expoente
3,8), o "+", o "-", o "x" e o "=" na tecla de destaque. A composicao de 1024 do iOS vai inteira para a area que nenhuma
mascara do lancador corta (o circulo de 66 dp no centro), para o icone nao perder canto em nenhum formato.

    python3 -I tools/icones-calculadora/gerar-android.py

Grava em Android/app/src/main/res (mipmap-anydpi-v26/ic_calc_<cor>.xml, drawable/ic_calc_<cor>_frente.xml e
values/cores_da_calculadora.xml). Sem dependencia nenhuma.
"""
import math
from pathlib import Path

RAIZ = Path(__file__).resolve().parents[2]
RES = RAIZ / "Android/app/src/main/res"

# As cores do iOS (App/EscaliburWallet/Services/CalculatorMode.swift, `Icon.colors`).
ICONES = {
    "laranja": dict(fundo="1E1E1E", tecla="404040", acento="FF7A00", glifo="FFFFFF", sobre="FFFFFF"),
    "azul": dict(fundo="1E1E1E", tecla="404040", acento="2F7BFF", glifo="FFFFFF", sobre="FFFFFF"),
    "grafite": dict(fundo="1E1E1E", tecla="404040", acento="F2F2F2", glifo="FFFFFF", sobre="1E1E1E"),
    "claro": dict(fundo="F7F7F8", tecla="E1E1E6", acento="2F7BFF", glifo="1E1E1E", sobre="FFFFFF"),
}

# A composicao de 1024 cabe num quadrado de 60 dp no centro do icone de 108: o canto de fora das teclas fica a 34,5 dp do
# centro, quase dentro do circulo de 66 dp que toda mascara mostra (a mascara redonda so arredonda a ponta das teclas).
LADO = 60.0
ESCALA = LADO / 1024.0
DESLOCAMENTO = (108.0 - LADO) / 2


def ponto(x, y):
    return f"{DESLOCAMENTO + x * ESCALA:.3f},{DESLOCAMENTO + y * ESCALA:.3f}"


def superelipse(x, y, k, n=3.8, passos=96):
    cx, cy, r = x + k / 2, y + k / 2, k / 2
    pontos = []
    for i in range(passos):
        t = i / passos * math.pi * 2
        c, s = math.cos(t), math.sin(t)
        px = cx + r * math.copysign(abs(c) ** (2 / n), c)
        py = cy + r * math.copysign(abs(s) ** (2 / n), s)
        pontos.append(ponto(px, py))
    return "M" + " L".join(pontos) + " Z"


def barra(cx, cy, w, h):
    return f"M{ponto(cx - w / 2, cy - h / 2)} L{ponto(cx + w / 2, cy - h / 2)} L{ponto(cx + w / 2, cy + h / 2)} L{ponto(cx - w / 2, cy + h / 2)} Z"


def barra_girada(cx, cy, w, h, graus):
    a = math.radians(graus)
    cantos = [(-w / 2, -h / 2), (w / 2, -h / 2), (w / 2, h / 2), (-w / 2, h / 2)]
    pts = [ponto(cx + x * math.cos(a) - y * math.sin(a), cy + x * math.sin(a) + y * math.cos(a)) for x, y in cantos]
    return "M" + " L".join(pts) + " Z"


def frente(cores):
    p0, k = 60.0, 430.0
    p1 = 60.0 + 430.0 + 44.0
    a, b = p0 + k / 2, p1 + k / 2
    xl = 160 * math.sqrt(2) - 36
    caminhos = [
        (cores["tecla"], superelipse(p0, p0, k) + " " + superelipse(p1, p0, k) + " " + superelipse(p0, p1, k)),
        (cores["acento"], superelipse(p1, p1, k)),
        # "+" em cima a esquerda, "-" em cima a direita, "x" embaixo a esquerda.
        (cores["glifo"], " ".join([
            barra(a, a, 190, 36), barra(a, a, 36, 190), barra(b, a, 190, 36),
            barra_girada(a, b, xl, 36, 45), barra_girada(a, b, xl, 36, -45),
        ])),
        # "=" na tecla de destaque.
        (cores["sobre"], barra(b, b - 39, 190, 32) + " " + barra(b, b + 39, 190, 32)),
    ]
    corpo = "\n".join(
        f'    <path\n        android:fillColor="#FF{cor}"\n        android:pathData="{dados}" />' for cor, dados in caminhos
    )
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<!-- Gerado por tools/icones-calculadora/gerar-android.py: a mesma composicao do icone do iOS. -->\n"
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"\n'
        '    android:width="108dp"\n    android:height="108dp"\n'
        '    android:viewportWidth="108"\n    android:viewportHeight="108">\n'
        f"{corpo}\n</vector>\n"
    )


def adaptavel(nome):
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<!-- Gerado por tools/icones-calculadora/gerar-android.py. -->\n"
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        f'    <background android:drawable="@color/calc_{nome}_fundo" />\n'
        f'    <foreground android:drawable="@drawable/ic_calc_{nome}_frente" />\n'
        "</adaptive-icon>\n"
    )


def main():
    (RES / "drawable").mkdir(parents=True, exist_ok=True)
    (RES / "mipmap-anydpi-v26").mkdir(parents=True, exist_ok=True)
    cores_xml = ['<?xml version="1.0" encoding="utf-8"?>', "<!-- Gerado por tools/icones-calculadora/gerar-android.py. -->", "<resources>"]
    for nome, cores in ICONES.items():
        (RES / f"drawable/ic_calc_{nome}_frente.xml").write_text(frente(cores))
        (RES / f"mipmap-anydpi-v26/ic_calc_{nome}.xml").write_text(adaptavel(nome))
        cores_xml.append(f'    <color name="calc_{nome}_fundo">#FF{cores["fundo"]}</color>')
    cores_xml.append("</resources>")
    (RES / "values/cores_da_calculadora.xml").write_text("\n".join(cores_xml) + "\n")


if __name__ == "__main__":
    main()
