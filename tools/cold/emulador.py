#!/usr/bin/env python3
"""O EMULADOR da Escalibur Cold para os testes do Kit (nunca um aparelho), e quem "aperta" a tela dele.

Os testes de EscaliburCold (Kit/Tests/EscaliburColdTests) falam THP com o emulador pela porta UDP dele,
como o app falaria por Bluetooth. Este processo:
  1. copia o binario do emulador ja compilado (firmware/core/build/artifacts/T3W1/firmware-emu) para um
     perfil temporario, para nao depender de outro build que troque o arquivo no meio;
  2. sobe o modelo do TROPIC01 e o emulador em portas so do teste (UDP <porta> a <porta>+5, TCP <porta>+6;
     o emu.py fixa o modelo na 28992, que outro emulador pode estar usando);
  3. carrega a frase de teste SLIP-14 ("all" x 12), sem passphrase, com o PIN de teste 1234 (o firmware da Escalibur
     so pareia um celular com o PIN digitado na hora, e recusa parear carteira sem PIN, desde 24/11/2026);
  4. responde comandos por linha (stdin -> stdout), pelo debuglink do emulador (porta + 1). Nao abre
     canal THP para o teste: so le o codigo de pareamento que a tela mostra e aperta botoes.

  codigo <canal em hex>   -> "CODIGO 123456"  (o codigo que a tela do emulador mostra)
  confirma <paginas|->    -> "OK"             (pagina e confirma a tela nova, como o DebugUI do trezorlib; se a
                                               tela nova for o teclado do PIN, digita o PIN de teste)
  sim                     -> "OK"             (aperta o botao de confirmar na tela nova)
  reinicia                -> "OK"             (desliga e liga o emulador, mesmo armazenamento)
  abre-nfc                -> "OK"             (Menu > Settings > Device > Connect a phone: a tela de encostar, NFC ligado)
  pin-e-conectar          -> "OK"             (depois do toque 1 do pareamento: digita o PIN e confirma "Before you continue")
  codigo-nfc              -> "CODIGO 123456"  (o codigo que a tela "Enter this code in the app" mostra)
  permite                 -> "OK"             (confirma "conectado", se houver, e Permitir em "Read addresses")
  assina                  -> "OK"             (o dono confere e desliza: confirma cada tela da revisao ate a inicial)
  eco                     -> "OK"
  sair (ou fim do stdin)  -> "TCHAU", desliga o emulador e o modelo
Erro: "ERRO <texto>". Antes do primeiro comando: "PRONTO <porta>". Parado, entre um comando e outro, o auxiliar digita o
PIN de teste em todo teclado de PIN que aparecer (o PIN do pareamento, o de destravar pelo handshake).

Rodar com o Python do firmware: `source ~/projects/escalibur-cold/env.sh && python -u emulador.py 21500`.
So a frase de teste publica, nunca uma de verdade. O firmware e somente leitura para este script.
"""

import os
import select
import shutil
import sys
import tempfile
import time
from pathlib import Path

FIRMWARE = Path(os.environ.get("ESCALIBUR_COLD_FIRMWARE", Path.home() / "projects/escalibur-cold/firmware"))
# O trezorlib da mesma pasta do emulador (o .venv aponta para a base antiga): as mensagens e a debug link batem.
sys.path.insert(0, str(FIRMWARE / "python/src"))

from trezorlib import models  # noqa: E402
from trezorlib._internal.emulator import CoreEmulator, TropicModel
from trezorlib.debuglink import DebugLink, DebugUI, load_device
from trezorlib import device as tdevice  # noqa: E402
from trezorlib import messages  # noqa: E402
from trezorlib.messages import DebugTouchEventType as T  # noqa: E402
from trezorlib.messages import DebugWaitType
from trezorlib.transport.udp import UdpTransport

CORE = FIRMWARE / "core"
BINARIO = CORE / "build/artifacts/T3W1/firmware-emu"
TROPIC_CONFIG = FIRMWARE / "tests/tropic_model/firmware_config/current.yml"
FRASE_TESTE = " ".join(["all"] * 12)
PIN_TESTE = "1234"


def responde(texto: str) -> None:
    sys.stdout.write(texto + "\n")
    sys.stdout.flush()


def espera_tela_nova(debug: DebugLink, anterior: str | None, prazo: float = 15.0) -> str:
    """Espera uma tela que nao seja a inicial nem a ultima em que este processo apertou: o aparelho so
    avisa a mudanca de tela depois que o host manda o ButtonAck, e o comando pode chegar antes."""
    limite = time.monotonic() + prazo
    while True:
        tela = debug.read_layout(wait=False)
        if tela.json_str and tela.json_str != anterior and "Homescreen" not in tela.all_components():
            return tela.json_str
        if time.monotonic() > limite:
            raise TimeoutError("nenhuma tela nova para confirmar")
        time.sleep(0.1)


def abre_debuglink(porta: int) -> tuple[DebugLink, DebugUI]:
    debug = DebugLink(UdpTransport(f"127.0.0.1:{porta}").find_debug())
    debug.model = models.T3W1
    debug.version = (2, 13, 1)
    # IMMEDIATE: depois de apertar, nao espera a proxima tela. Com CURRENT_LAYOUT o aparelho acusa "layout
    # deadlock" quando o proximo passo depende do host (que pode estar esperando este processo responder).
    debug.input_wait_type = DebugWaitType.IMMEDIATE
    return debug, DebugUI(debug)


def teclado_de_pin(debug: DebugLink) -> bool:
    """A tela agora e o teclado do PIN? Se for, digita o PIN de teste."""
    tela = debug.read_layout(wait=False)
    if "PinKeyboard" in tela.all_components():
        debug.input(PIN_TESTE)
        return True
    return False


def espera_tela(debug: DebugLink, *textos: str, prazo: float = 20.0) -> str:
    """A tela que tem todos os textos (o JSON da tela, com os paragrafos juntados)."""
    limite = time.monotonic() + prazo
    while True:
        j = debug.read_layout(wait=False).json_str.replace('", "\\n", "', " ")
        if all(t in j for t in textos):
            return j
        if time.monotonic() > limite:
            raise TimeoutError(f"tela sem {textos}: {j[:200]}")
        time.sleep(0.1)


def toque(debug: DebugLink, x0: int, y0: int, x1: int, y1: int, pausa: float = 0.35) -> None:
    """Um arrasto (a debug link so manda o inicio e o fim), como o tools/capturas_lote3.py."""
    debug._decision(messages.DebugLinkDecision(x=x0, y=y0, touch_event_type=T.TOUCH_START), wait=False)
    time.sleep(0.12)
    debug._decision(messages.DebugLinkDecision(x=x1, y=y1, touch_event_type=T.TOUCH_END), wait=False)
    time.sleep(pausa)


def confirma_tela(debug: DebugLink, ui: DebugUI, paginas: int | None = None) -> None:
    """Confirma a tela de agora como o dono: o teclado do PIN leva o PIN de teste; a pagina da revisao da interface
    nova (EscaliburPage com o deslizar "Assinar") e rolada ate o fim e deslizada; as outras, como o DebugUI."""
    if teclado_de_pin(debug):
        return
    tela = debug.read_layout(wait=False)
    if "EscaliburPage" in tela.all_components() and tela.find_values_by_key("slide"):
        for _ in range(12):
            if debug.read_layout(wait=False).find_unique_value_by_key("seen_end", default=True, only_type=bool):
                break
            toque(debug, 190, 400, 190, 100)
        time.sleep(0.3)
        toque(debug, 60, 460, 330, 460, 0.6)
        return
    ui._paginate_and_confirm(paginas)


def fecha_aviso(debug: DebugLink, j: str) -> None:
    """Fecha um aviso: na interface nova (MessageScreen) pela pilula do meio, como o tools/teste_ponta_a_ponta.py."""
    if "MessageScreen" in j:
        debug.click((190, 460))
    else:
        debug.press_yes()
    time.sleep(0.4)


def abre_nfc(debug: DebugLink) -> None:
    """Menu > Settings > Device > Connect a phone, como o tools/teste_nfc.py (textos do en.json). Antes, fecha o aviso de
    fim de um toque ("The phone read the addresses", "Phone connected") se ainda estiver na tela."""
    limite = time.monotonic() + 20
    while "Homescreen" not in (j := debug.read_layout(wait=False).json_str):
        if "Allow this phone" in j:
            debug.press_yes()
        elif any(x in j for x in ("read the addresses", "Phone connected", '"Done"', "Nothing was signed")):
            fecha_aviso(debug, j)
        elif "Connect a phone" in j:
            return  # a tela de encostar ja esta aberta
        if time.monotonic() > limite:
            raise TimeoutError("sem a tela inicial: " + j[:200])
        time.sleep(0.3)
    botoes = debug.screen_buttons
    debug.click(botoes.home_menu() if hasattr(botoes, "home_menu") else botoes.ok())
    espera_tela(debug, "DeviceMenuScreen")
    # A versao junta tem Menu > Device direto; a antiga, Menu > Settings > Device. Desde as telas novas (escalibur-tudo),
    # Connect a phone fica dentro de Device > Paired phones (o item pode levar a contagem depois do nome).
    for item in ("Settings", "Device", "Paired phones", "Connect a phone"):
        time.sleep(0.5)
        menu = debug.read_layout(wait=False).vertical_menu_content()
        if item in ("Settings", "Paired phones") and not any(x.startswith(item) for x in menu):
            continue
        debug.button_actions.navigate_to_menu_item(next(i for i, x in enumerate(menu) if x == item or x.startswith(item)))
    espera_tela(debug, "Connect a phone")


def proxima_linha() -> str | None:
    """Uma linha do stdin, ou None se nada chegou em 0,2 s (para olhar o teclado do PIN entre os comandos)."""
    pronto, _, _ = select.select([sys.stdin], [], [], 0.2)
    if not pronto:
        return None
    linha = sys.stdin.readline()
    return linha if linha else "sair"


def atende(porta: int, emulador: CoreEmulator) -> None:
    debug, ui = abre_debuglink(porta)
    ultima: str | None = None
    responde(f"PRONTO {porta}")
    while True:
        linha = proxima_linha()
        if linha is None:
            try:
                teclado_de_pin(debug)
            except Exception:  # noqa: BLE001
                pass
            continue
        partes = linha.split()
        if not partes:
            continue
        comando, args = partes[0], partes[1:]
        try:
            if comando == "sair":
                return
            if comando == "codigo":
                info = debug.pairing_info(thp_channel_id=bytes.fromhex(args[0]))
                if info.code_entry_code is None:
                    responde("ERRO sem codigo")
                else:
                    responde(f"CODIGO {info.code_entry_code:06}")
            elif comando == "confirma":
                ultima = espera_tela_nova(debug, ultima)
                confirma_tela(debug, ui, None if not args or args[0] == "-" else int(args[0]))
                responde("OK")
            elif comando == "sim":
                ultima = espera_tela_nova(debug, ultima)
                debug.press_yes()
                responde("OK")
            elif comando == "abre-nfc":
                abre_nfc(debug)
                responde("OK")
            elif comando == "pin-e-conectar":
                j = debug.read_layout(wait=False).json_str
                limite = time.monotonic() + 30
                # A tela da base ("Before you continue") ou, desde as telas novas, "Connect to the app?" com o segurar
                # de 3 s, que o press_yes da debug link confirma (tools/teste_nfc.py, espera_pedido).
                while "Before you continue" not in j and "Connect to the app?" not in j:
                    teclado_de_pin(debug)
                    if time.monotonic() > limite:
                        raise TimeoutError("sem a tela de conectar")
                    time.sleep(0.2)
                    j = debug.read_layout(wait=False).json_str
                debug.press_yes()
                espera_tela(debug, "Hold it here again")
                responde("OK")
            elif comando == "codigo-nfc":
                import re

                j = espera_tela(debug, "Enter this code in the app")
                m = re.search(r"\b(\d{3}) (\d{3})\b", j)
                if not m:
                    raise ValueError("codigo nao achado")
                responde(f"CODIGO {m.group(1)}{m.group(2)}")
            elif comando == "permite":
                limite = time.monotonic() + 20
                while True:
                    j = debug.read_layout(wait=False).json_str
                    if "Read addresses" in j or "Allow this phone" in j:
                        debug.press_yes()
                        break
                    if "Phone connected" in j:
                        fecha_aviso(debug, j)
                        time.sleep(0.6)
                    if time.monotonic() > limite:
                        raise TimeoutError("sem a tela de permitir: " + j[:200])
                    time.sleep(0.3)
                responde("OK")
            elif comando == "assina":
                # O dono confere e assina: confirma cada tela nova da revisao (a primeira abre sozinha depois da entrega)
                # e para na inicial ou na tela `ate` (pelo NFC, "Hold again to finish"), sem tocar nela.
                ate = " ".join(args) if args else None
                limite = time.monotonic() + 120
                vistas = 0
                anterior = None
                while True:
                    tela = debug.read_layout(wait=False)
                    j = tela.json_str
                    if ate and ate in j:
                        break
                    casa = "Homescreen" in tela.all_components()
                    if casa and vistas:
                        break
                    if time.monotonic() > limite:
                        raise TimeoutError(f"a revisao nao terminou ({vistas} telas): " + j[:200])
                    if casa or j == anterior or "Connect a phone" in j or "Transaction signed" in j:
                        time.sleep(0.3)
                        continue
                    anterior = j
                    vistas += 1
                    confirma_tela(debug, ui)
                    time.sleep(0.6)
                responde(f"OK {vistas}")
            elif comando == "eco":
                responde("OK")
            elif comando == "reinicia":
                # Desliga e liga o emulador com o mesmo armazenamento (frase, segredo das credenciais): como
                # desligar e ligar o aparelho. Os canais abertos somem. Com o PIN de teste o emulador liga na tela do
                # PIN e nem o UDP nem a debuglink respondem antes dela: este comando falha (teste marcado no Kit).
                debug.close()
                emulador.stop()
                emulador.start()
                debug, ui = abre_debuglink(porta)
                ultima = None
                responde("OK")
            else:
                responde(f"ERRO comando desconhecido: {comando}")
        except Exception as e:  # noqa: BLE001
            responde(f"ERRO {type(e).__name__}: {e}".replace("\n", " "))


def sobe_bloqueio(emulador: CoreEmulator, porta: int) -> None:
    """O emulador bloqueia sozinho em 40 s, e bloquear apaga o pedido e a assinatura guardada: o bloqueio automatico
    sobe para longe. A confirmacao da tela (e o PIN, se pedir) e apertada pela debug link numa linha paralela."""
    import threading

    erro: list[BaseException] = []

    def aplica() -> None:
        try:
            tdevice.apply_settings(emulador.client.get_session(passphrase=None), auto_lock_delay_ms=0x2000_0000,
                                   auto_lock_delay_battery_ms=10 * 60 * 1000)
        except BaseException as e:  # noqa: BLE001
            erro.append(e)

    linha = threading.Thread(target=aplica, daemon=True)
    linha.start()
    debug, ui = abre_debuglink(porta)
    anterior = None
    limite = time.monotonic() + 30
    while linha.is_alive() and time.monotonic() < limite:
        tela = debug.read_layout(wait=False)
        if tela.json_str != anterior and "Homescreen" not in tela.all_components():
            anterior = tela.json_str
            try:
                confirma_tela(debug, ui)
            except Exception:  # noqa: BLE001
                pass
        time.sleep(0.3)
    linha.join(timeout=5)
    debug.close()
    if erro:
        raise erro[0]


def main() -> int:
    porta = int(sys.argv[1])
    if not BINARIO.is_file():
        responde(f"ERRO emulador nao encontrado: {BINARIO}")
        return 2
    with tempfile.TemporaryDirectory(prefix="escalibur-cold-emu-") as perfil:
        binario = Path(perfil) / "firmware-emu"
        shutil.copy2(BINARIO, binario)
        tropic = TropicModel(profile_dir=perfil, configfile=TROPIC_CONFIG, port=porta + 6)
        emulador = CoreEmulator(
            binario, perfil, logfile=Path(perfil) / "trezor.log", port=porta, headless=True, debug=True,
            workdir=CORE / "src", tropic_model_port=porta + 6, disable_animation=True,
        )
        tropic.start()
        try:
            emulador.start()
            try:
                emulador.client.wipe_device()
                load_device(emulador.client.get_session(passphrase=None), [FRASE_TESTE], pin=PIN_TESTE,
                            passphrase_protection=False, label="SLIP-0014")
                sobe_bloqueio(emulador, porta)
                atende(porta, emulador)
            finally:
                emulador.stop()
        finally:
            tropic.stop()
    responde("TCHAU")
    return 0


if __name__ == "__main__":
    sys.exit(main())
