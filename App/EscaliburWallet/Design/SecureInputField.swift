import EscaliburCore
import SwiftUI
import UIKit

/// Campo de senha que escreve direto num buffer seguro.
///
/// O `SecureField` do SwiftUI guarda o texto numa `String`, que cresce realocando e
/// deixa no heap cada prefixo digitado ("c", "co", "cor"...). Aqui o `UITextField`
/// nunca guarda o texto: cada tecla vira bytes no `SecureBytes` e o campo mostra so
/// pontos. Teclado do sistema forcado (teclados de terceiros ja estao bloqueados no
/// app), sem correcao, sem sugestao, sem ferramentas de escrita.
struct SecureInputField: UIViewRepresentable {
    /// Sair do app ou travar zera os campos `wipesOnLeave` abertos (05/11/2026): o `onDisappear` do SwiftUI
    /// nao roda com a cena no segundo plano, e o que estava digitado ficaria na memoria ate a volta. So os de
    /// conferir e de usar e descartar: os de criar e importar ficam, porque a propria previa manda comparar os
    /// enderecos noutro app.
    static let wipeAll = Notification.Name("escalibur.secureInputField.wipeAll")

    let buffer: SecureBytes
    var wipesOnLeave = false
    @Binding var length: Int
    var placeholder: String = ""
    /// Abre o teclado assim que o campo aparece (quem tocou para digitar uma senha).
    var focusOnAppear = false
    /// Mostra o texto enquanto e `true` (o dono segura o dedo no campo). Compartilhado
    /// entre a passphrase e a repeticao: segurar em uma mostra as duas.
    var reveal: Binding<Bool>? = nil
    /// Esconde os pontos e o cursor: a cifra viva e o cursor dela sao desenhados por cima.
    /// O cursor do sistema seguia a largura dos pontos, e os glifos sao mais estreitos: ele
    /// corria na frente do que foi digitado (pedido do dono, 16/10/2026).
    var concealed = false
    /// Se o campo esta com o teclado, para quem desenha o cursor por cima.
    var editing: Binding<Bool>? = nil
    var onSubmit: (() -> Void)?
    /// Sempre no Safe Keyboard, sem o globo, com o ajuste ligado ou nao: o codigo com letras no lugar do PIN (07/12/2026).
    /// O teclado entra antes de o campo abrir, e o do iPhone nunca aparece nele.
    var forcesSafeKeyboard = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        // O codigo no lugar do PIN: sem colar, copiar, recortar, selecionar, trocar nem ler texto da camera.
        let field = forcesSafeKeyboard ? NoPasteTextField() : UITextField()
        field.delegate = context.coordinator
        context.coordinator.field = field
        field.isSecureTextEntry = true
        field.textContentType = nil
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        if #available(iOS 18.0, *) { field.writingToolsBehavior = .none }
        field.keyboardAppearance = .dark
        field.returnKeyType = .done
        field.textColor = UIColor(Palette.ink)
        field.tintColor = UIColor(Palette.ink)
        field.font = .systemFont(ofSize: 20, weight: .medium)
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: UIColor(Palette.inkDead)])
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        if forcesSafeKeyboard { SafeKeyboardInstaller.shared.forceSafeKeyboard(on: field) }
        if focusOnAppear { DispatchQueue.main.async { field.becomeFirstResponder() } }
        if reveal != nil {
            let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pressed(_:)))
            press.minimumPressDuration = 0.35
            press.cancelsTouchesInView = true
            // Os gestos do proprio campo (a lupa do cursor, a selecao) esperam este falhar:
            // segurar mostra o que foi digitado, e nao abre a lupa (pedido do dono,
            // 18/10/2026). Um toque curto falha este na hora e segue para o campo.
            press.delegate = context.coordinator
            field.addGestureRecognizer(press)
        }
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        // Desligado (a guarda de captura desliga a tela): nada de foco nem de teclado.
        field.isEnabled = context.environment.isEnabled
        if !field.isEnabled, field.isFirstResponder { field.resignFirstResponder() }
        let revealed = reveal?.wrappedValue == true
        field.textColor = concealed && !revealed ? .clear : UIColor(Palette.ink)
        field.tintColor = concealed && !revealed ? .clear : UIColor(Palette.ink)
        Self.show(buffer, in: field, revealed: revealed)
    }

    /// Pontos, ou o texto enquanto o dono segura. O texto revelado vira uma `String` so
    /// para o UIKit desenhar (e o preco de mostrar), e sai do campo assim que ele solta.
    static func show(_ buffer: SecureBytes, in field: UITextField, revealed: Bool) {
        if revealed {
            if field.isSecureTextEntry { field.isSecureTextEntry = false }
            let text = buffer.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            if field.text != text { field.text = text }
        } else {
            if !field.isSecureTextEntry { field.isSecureTextEntry = true }
            let dots = String(repeating: "•", count: scalarCount(buffer))
            if field.text != dots { field.text = dots }
        }
    }

    /// Quantos caracteres (escalares Unicode) o buffer tem, contados pelos bytes que nao
    /// continuam um anterior (UTF-8: 10xxxxxx continua). Um ponto por caractere, e nao por
    /// byte: com um ponto por byte, o apagar tirava so o ultimo byte de "ç" e deixava o
    /// primeiro solto, um caractere invalido na senha (auditoria 4, C7-15).
    static func scalarCount(_ buffer: SecureBytes) -> Int {
        buffer.withUnsafeBytes { raw in raw.reduce(0) { $1 & 0xC0 == 0x80 ? $0 : $0 + 1 } }
    }

    /// Onde comeca o caractere numero `scalars` (ou o fim), em bytes.
    static func byteOffset(_ buffer: SecureBytes, scalars: Int) -> Int {
        buffer.withUnsafeBytes { raw in
            var seen = 0
            for (offset, byte) in raw.enumerated() where byte & 0xC0 != 0x80 {
                if seen == scalars { return offset }
                seen += 1
            }
            return raw.count
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate, UIGestureRecognizerDelegate {
        var parent: SecureInputField
        weak var field: UITextField?

        init(_ parent: SecureInputField) {
            self.parent = parent
            super.init()
            // O observador por seletor sai sozinho quando o coordenador some. O aviso sai na thread principal.
            if parent.wipesOnLeave {
                NotificationCenter.default.addObserver(self, selector: #selector(wipeAllFields), name: SecureInputField.wipeAll, object: nil)
            }
        }

        @objc private func wipeAllFields() {
            MainActor.assumeIsolated { wipe() }
        }

        @MainActor private func wipe() {
            parent.buffer.wipe()
            parent.reveal?.wrappedValue = false
            if parent.length != 0 { parent.length = 0 }
            field?.text = ""
        }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            // Revelado, o campo so mostra: editar no meio do texto a mostra nao existe.
            guard parent.reveal?.wrappedValue != true else { return false }
            // O codigo no lugar do PIN so entra tecla a tecla pelo Safe Keyboard: um texto de mais de um caractere de uma vez
            // (colado, arrastado de outro app, ditado, preenchido) nao entra (revisao de 07/12/2026).
            if parent.forcesSafeKeyboard, string.count > 1 { return false }
            let buffer = parent.buffer
            // O buffer so cresce no fim. Uma troca a partir de `range.location` corta dali
            // em diante e escreve o novo: selecionar tudo e digitar apaga tudo e fica so a
            // tecla nova; apagar no fim tira o ultimo caractere inteiro. O campo mostra um
            // ponto por caractere, entao a posicao na tela e o numero de caracteres.
            let keep = SecureInputField.byteOffset(buffer, scalars: max(range.location, 0))
            buffer.removeLast(buffer.count - keep)
            if !string.isEmpty {
                let bytes = Array(string.utf8)
                if buffer.count + bytes.count <= buffer.capacity {
                    bytes.withUnsafeBufferPointer { buffer.append(contentsOf: $0) }
                }
            }
            field.text = String(repeating: "•", count: SecureInputField.scalarCount(buffer))
            parent.length = buffer.count
            return false
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            if parent.editing?.wrappedValue == false { parent.editing?.wrappedValue = true }
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            if parent.editing?.wrappedValue == true { parent.editing?.wrappedValue = false }
        }

        /// Qualquer outro gesto no campo (ou dentro dele) espera o "segurar para ver" falhar.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let field = gestureRecognizer.view, let view = other.view else { return false }
            return view === field || view.isDescendant(of: field)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            false
        }

        @objc func pressed(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: parent.reveal?.wrappedValue = true
            case .ended, .cancelled, .failed: parent.reveal?.wrappedValue = false
            default: break
            }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            parent.onSubmit?()
            return true
        }
    }
}

/// O campo do codigo no lugar do PIN (revisao de 07/12/2026): o menu de edicao nao oferece colar (em nenhuma forma), recortar,
/// copiar, selecionar, trocar, nem o texto da camera, e o campo nao aceita colar pelo sistema (`pasteConfiguration`). Os itens
/// do menu que o iOS acrescenta sem nome publico (com "_") tambem nao, e o "replace:" sai pelo nome (sem montar seletor por
/// texto, que a regra de reflexao do verificador proibe).
final class NoPasteTextField: UITextField {
    private static let refused: Set<Selector> = [
        #selector(UIResponderStandardEditActions.paste(_:)),
        #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:)),
        #selector(UIResponderStandardEditActions.pasteAndGo(_:)),
        #selector(UIResponderStandardEditActions.pasteAndSearch(_:)),
        #selector(UIResponderStandardEditActions.cut(_:)),
        #selector(UIResponderStandardEditActions.copy(_:)),
        #selector(UIResponderStandardEditActions.select(_:)),
        #selector(UIResponderStandardEditActions.selectAll(_:)),
        #selector(UIResponder.captureTextFromCamera(_:)),
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        pasteConfiguration = nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let name = NSStringFromSelector(action)
        if Self.refused.contains(action) || name.hasPrefix("_") || name.lowercased().contains("paste") || name.lowercased().contains("replace") {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }
}

/// O campo de senha com moldura, no padrao de campo do app.
struct PasswordBox: View {
    let buffer: SecureBytes
    @Binding var length: Int
    var placeholder: String
    var focusOnAppear = false
    /// Segurar o dedo no campo mostra o texto (o mesmo estado nos dois campos de uma
    /// passphrase e da repeticao dela).
    var reveal: Binding<Bool>? = nil
    var onSubmit: (() -> Void)?
    /// A cifra viva do que foi digitado (`LiveCipher`), no lugar dos pontos: os glifos
    /// trocam num relogio de 12 Hz, como os das palavras.
    var glyphs: ((UInt64) -> String)? = nil
    /// Zera ao sair do app ou travar (`SecureInputField.wipesOnLeave`).
    var wipesOnLeave = false
    /// Sempre no Safe Keyboard (`SecureInputField.forcesSafeKeyboard`).
    var forcesSafeKeyboard = false
    @State private var editing = false

    var body: some View {
        let ciphered = glyphs != nil && length > 0 && reveal?.wrappedValue != true
        SecureInputField(buffer: buffer, wipesOnLeave: wipesOnLeave, length: $length, placeholder: placeholder, focusOnAppear: focusOnAppear, reveal: reveal,
                         concealed: ciphered, editing: $editing, onSubmit: onSubmit, forcesSafeKeyboard: forcesSafeKeyboard)
            // O campo na altura inteira da caixa: segurar o dedo em qualquer ponto dela mostra o
            // texto, e nao so perto da linha do cursor (pedido do dono, 23/10/2026).
            .frame(maxHeight: .infinity)
            .overlay(alignment: .leading) {
                if ciphered, let glyphs {
                    TimelineView(.periodic(from: .now, by: 1.0 / 12)) { context in
                        let time = context.date.timeIntervalSinceReferenceDate
                        HStack(spacing: 1) {
                            // Senha longa: os glifos cortam no comeco, e o fim e o cursor ficam
                            // sempre a vista, dentro do campo (16/10/2026).
                            Text(verbatim: glyphs(UInt64(time * 12)))
                                .font(.system(size: 17, weight: .medium, design: .monospaced))
                                .foregroundStyle(Palette.inkSoft)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .layoutPriority(-1)
                            // O cursor logo depois do ultimo glifo, piscando como o do sistema.
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Palette.ink)
                                .frame(width: 2, height: 22)
                                .opacity(editing && Int(time * 2) % 2 == 0 ? 1 : 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .allowsHitTesting(false)
                }
            }
            // Os glifos e o texto revelado ficam fora da captura (os pontos ja ficavam).
            .protectedFromCapture()
            .padding(.horizontal, Space.md)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edgeStrong, lineWidth: 1))
            )
    }
}
