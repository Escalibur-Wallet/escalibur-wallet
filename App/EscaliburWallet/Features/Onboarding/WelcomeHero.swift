import AVFoundation
import Combine
import EscaliburCore
import SwiftUI

/// A abertura das boas-vindas (pedido do dono, 16/10/2026): a espada cravada no pico ao
/// amanhecer, com as moedas vindo dos dois lados e sumindo no horizonte atras dela, em loop
/// e sem som, com a camera parada. O video tem 7,5 s em HEVC, sem faixa de audio (uns 480
/// KB); a emenda do loop cai num trecho sem moedas na tela.
///
/// O primeiro quadro fica embaixo do video, para nao piscar preto enquanto ele carrega.
/// Com Reduzir Movimento, so ele, parado.
struct WelcomeHero: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Image("AberturaEspada").resizable()
            if !reduceMotion, let url = Bundle.main.url(forResource: "abertura-espada", withExtension: "mp4") {
                LoopingVideo(url: url)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Um video mudo em loop, preenchendo o espaco. Toca quando entra numa janela, quando o app
/// volta a ficar ativo ou a frente, e refaz o loop que parou; pausa ao sair da janela.
///
/// Antes, o unico caminho de volta era um `play()` no `didBecomeActive`, e o `play()` comecava
/// ja no init, antes de a vista estar numa janela. O comeco que aparece logo depois de apagar
/// a ultima carteira nasce com o app inativo (o Face ID terminando, o aviso do icone do iPhone
/// logo em seguida): um item que falhou ou um loop que acabou nao voltavam com `play()`, e o
/// video ficava parado ate reabrir o app (iPhone do dono, 29/11/2026). Agora cada volta confere
/// o loop: morto (o looper falhou, o item falhou ou a fila acabou), e refeito uma vez
/// (`LoopRecovery`), e de novo so depois de voltar a tocar ou de o app voltar a ficar ativo.
private struct LoopingVideo: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PlayerView {
        PlayerView(url: url)
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.resume()
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.stop()
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }

        private let url: URL
        private let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?
        private var looperWatch: AnyCancellable?
        private var playingWatch: AnyCancellable?
        private var observers: [any NSObjectProtocol] = []
        private var recovery = LoopRecovery()
        private var stopped = false

        init(url: URL) {
            self.url = url
            super.init(frame: .zero)
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            if let layer = layer as? AVPlayerLayer {
                layer.player = player
                layer.videoGravity = .resizeAspectFill
            }
            buildLooper()
            // Tocando de novo: a proxima falha pode refazer o loop outra vez.
            playingWatch = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
                MainActor.assumeIsolated {
                    if status == .playing { self?.recovery.played() }
                }
            }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.recovery.activated()
                        self?.resume()
                    }
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resume() }
                },
                // O servidor de midia do iPhone reiniciou: todo player de antes morreu.
                center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.rebuild() }
                },
                center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
                    let item = (note.object as AnyObject?).map(ObjectIdentifier.init)
                    MainActor.assumeIsolated {
                        guard let self, self.owns(item) else { return }
                        self.rebuild()
                    }
                },
                center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main) { [weak self] note in
                    let item = (note.object as AnyObject?).map(ObjectIdentifier.init)
                    MainActor.assumeIsolated {
                        guard let self, self.owns(item) else { return }
                        self.resume()
                    }
                },
            ]
            resume()
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { player.pause() } else { resume() }
        }

        /// Toca, se pode: numa janela, com o app fora do segundo plano. O loop morto e refeito antes.
        func resume() {
            guard canPlay else { return }
            if loopIsDead {
                rebuild()
                return
            }
            if player.timeControlStatus != .playing { player.play() }
        }

        func stop() {
            stopped = true
            player.pause()
            looper?.disableLooping()
            looperWatch = nil
            playingWatch = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }

        private var canPlay: Bool {
            !stopped && window != nil && UIApplication.shared.applicationState != .background
        }

        /// O looper falhou ou foi cancelado, o player ou o item de agora falharam, ou a fila acabou com o looper pronto.
        private var loopIsDead: Bool {
            guard let looper else { return true }
            if looper.status == .failed || looper.status == .cancelled { return true }
            if player.status == .failed || player.currentItem?.status == .failed { return true }
            return looper.status == .ready && player.currentItem == nil
        }

        private func owns(_ item: ObjectIdentifier?) -> Bool {
            guard let item else { return false }
            return player.items().contains { ObjectIdentifier($0) == item }
        }

        /// Refaz o loop do zero, uma vez (`LoopRecovery`). No segundo plano, fica para a volta (`resume`).
        private func rebuild() {
            guard canPlay, recovery.mayRebuild() else { return }
            looper?.disableLooping()
            player.pause()
            player.removeAllItems()
            buildLooper()
            player.play()
        }

        private func buildLooper() {
            let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            self.looper = looper
            looperWatch = looper.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
                MainActor.assumeIsolated {
                    if status == .failed { self?.resume() }
                }
            }
        }
    }
}
