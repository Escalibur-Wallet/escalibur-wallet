import EscaliburNetwork
import SwiftUI

/// O que a pagina da moeda mostra abaixo do grafico, como as boas corretoras: mercado,
/// faixa de 24 horas, maxima historica, oferta e um "Sobre" curto.
///
/// Os tres numeros da lista aparecem na hora; o resto chega quando a pagina abre
/// (`MarketService.coinDetails`, guardado por 5 minutos, e pedido de novo enquanto a pagina
/// fica aberta se nao veio) e so o que a fonte entregou aparece. Nenhum link e tocavel por enquanto.
struct MarketFacts: View {
    @Environment(AppSession.self) private var session
    let coin: MarketCoin

    @State private var details: MarketCoinDetails?
    @State private var loading = true

    private var currency: Fmt.Currency { session.currency }
    private var price: Double { details?.price ?? coin.price }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            market
            if let details {
                // A moeda da busca chega sem preco na mao (0): sem o preco da fonte, a faixa nao tem onde marcar.
                if let low = details.low24h, let high = details.high24h, high > low, price > 0 {
                    DayRange(low: low, high: high, price: price, currency: currency)
                }
                if let ath = details.allTimeHigh { allTimeHigh(ath, details: details) }
                supply(details)
                if let about = details.about { aboutSection(about, portuguese: details.aboutInPortuguese) }
            } else if loading {
                VStack(alignment: .leading, spacing: Space.sm) {
                    SkeletonBar(width: 140, height: 16)
                    SkeletonBar(width: 220)
                    SkeletonBar(width: 180)
                }
            }
            footer
        }
        .task(id: session.metadata.settings.currency) { await load() }
    }

    private func load() async {
        #if DEBUG
        // `-rede-gravada`: as respostas gravadas dos testes de interface, como no Mercado (`DebugDemo.recordedMarket`).
        let market = DebugDemo.recordedMarket ?? MarketService.shared
        #else
        let market = MarketService.shared
        #endif
        let id = coin.id
        let currency = session.metadata.settings.currency
        loading = true
        await Self.keepLoading(fetch: { try? await market.coinDetails(id: id, currency: currency) }) { found in
            details = found
            loading = false
        }
    }

    /// Sem as duas fontes na hora em que a pagina abriu, o resto da pagina nunca aparecia (B-APP-4). Com a pagina aberta,
    /// o detalhe e pedido de novo, espacado (o CoinGecko sem chave limita por IP): na hora, depois de 5, 15, 30 e 60 s, e
    /// dai a cada 60 s, ate chegar ou o `.task` cancelar (saiu da pagina ou trocou a moeda). A primeira resposta vai para
    /// `shown` mesmo vazia (o rodape diz que nao carregou); as seguintes, so quando trazem o detalhe. O ultimo bom,
    /// marcado como antigo, conta como carregado.
    static func keepLoading<Value>(
        fetch: () async -> Value?,
        pause: (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        shown: (Value?) -> Void
    ) async {
        var attempt = 0
        while true {
            let found = await fetch()
            // Cancelado no meio do pedido (trocou a moeda): quem responde agora e o `.task` novo, e este nao escreve por cima.
            guard !Task.isCancelled else { return }
            if attempt == 0 || found != nil { shown(found) }
            guard found == nil, !Task.isCancelled else { return }
            do { try await pause(retryDelays[min(attempt, retryDelays.count - 1)]) } catch { return }
            guard !Task.isCancelled else { return }
            attempt += 1
        }
    }

    static let retryDelays: [Double] = [5, 15, 30, 60]

    // MARK: Mercado

    private var market: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Sobre o mercado").typeStyle(.heading).foregroundStyle(Palette.ink)
            FactGrid(items: marketItems)
        }
    }

    private var marketItems: [Fact] {
        var items = [
            Fact(String(localized: "Capitalização"), (details?.marketCap ?? coin.marketCap).map { Fmt.compact($0, currency) }),
            Fact(String(localized: "Volume em 24h"), (details?.volume24h ?? coin.volume24h).map { Fmt.compact($0, currency) }),
            Fact(String(localized: "Posição no mercado"), (details?.rank ?? coin.rank).map { "\($0)º" }),
        ]
        if let diluted = details?.fullyDilutedValuation {
            items.append(Fact(String(localized: "Valor totalmente diluído"), Fmt.compact(diluted, currency)))
        }
        return items
    }

    // MARK: Maxima historica

    private func allTimeHigh(_ ath: Double, details: MarketCoinDetails) -> some View {
        let when = details.allTimeHighDate.map { "Em \(Fmt.longDay($0))" }
        return VStack(alignment: .leading, spacing: Space.xs) {
            Text("Máxima histórica").typeStyle(.action).foregroundStyle(Palette.ink)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.price(ath, currency)).typeStyle(.row).foregroundStyle(Palette.ink)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    if let when { Text(when).typeStyle(.note).foregroundStyle(Palette.inkMuted) }
                }
                Spacer(minLength: Space.sm)
                if let distance = details.fromAllTimeHigh {
                    Text(Self.distance(distance)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                        .multilineTextAlignment(.trailing)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// "87% abaixo da máxima"; perto dela, "Na máxima".
    static func distance(_ percent: Double) -> String {
        guard percent < -0.5 else { return String(localized: "Na máxima") }
        let value = abs(percent)
        return String(localized: "\(Fmt.grouped(value, fractionDigits: value < 10 ? 1 : 0, trimZeros: true))% abaixo da máxima")
    }

    // MARK: Oferta

    private func supplyItems(_ details: MarketCoinDetails) -> [Fact] {
        let symbol = coin.symbol.uppercased()
        let amount: (Double) -> String = { "\(Fmt.compact($0)) \(symbol)" }
        var items: [Fact] = []
        if let circulating = details.circulatingSupply { items.append(Fact(String(localized: "Em circulação"), amount(circulating))) }
        if let total = details.totalSupply { items.append(Fact(String(localized: "Oferta total"), amount(total))) }
        if let maximum = details.maxSupply {
            items.append(Fact(String(localized: "Oferta máxima"), amount(maximum)))
        } else if details.unlimitedSupply {
            items.append(Fact(String(localized: "Oferta máxima"), String(localized: "Sem teto")))
        }
        return items
    }

    @ViewBuilder
    private func supply(_ details: MarketCoinDetails) -> some View {
        let items = supplyItems(details)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("Oferta de moedas").typeStyle(.action).foregroundStyle(Palette.ink)
                FactGrid(items: items)
            }
        }
    }

    // MARK: Sobre

    private func aboutSection(_ text: String, portuguese: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Sobre o projeto").typeStyle(.action).foregroundStyle(Palette.ink)
            Text(verbatim: text).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !portuguese {
                Text("Texto em inglês, como a fonte publica.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
            }
        }
    }

    // MARK: Fonte

    @ViewBuilder
    private var footer: some View {
        if let details {
            let stamp = Fmt.stamp(details.fetchedAt)
            Text(details.isStale
                 ? "Sem conexão com as fontes agora. Dados de \(stamp), do \(details.source.rawValue)."
                 : "Dados do \(details.source.rawValue), às \(stamp).")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted)
        } else if !loading {
            Text("Não foi possível carregar mais dados desta moeda agora.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
        }
    }
}

/// Um numero e o que ele e. Sem valor, "sem dado".
struct Fact: Hashable {
    let label: String
    let value: String

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value ?? String(localized: "sem dado")
    }
}

/// Numeros em duas colunas: valor em cima, rotulo embaixo.
struct FactGrid: View {
    let items: [Fact]

    private let columns = [
        GridItem(.flexible(), spacing: Space.md, alignment: .topLeading),
        GridItem(.flexible(), spacing: Space.md, alignment: .topLeading),
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: Space.md) {
            ForEach(items, id: \.self) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.value).typeStyle(.row).foregroundStyle(Palette.ink)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Text(item.label).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Faixa de 24 horas: minima e maxima, com o preco de agora marcado entre elas.
struct DayRange: View {
    let low: Double
    let high: Double
    let price: Double
    let currency: Fmt.Currency

    /// Onde o preco cai na faixa. A maxima e a minima da fonte podem estar um pouco
    /// atras do preco vivo: o marcador fica na ponta.
    private var position: Double { min(max((price - low) / (high - low), 0), 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Faixa de 24 horas").typeStyle(.action).foregroundStyle(Palette.ink)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rail).frame(height: 4)
                    Capsule().fill(Palette.edgeStrong).frame(width: max(4, width * position), height: 4)
                    Circle().fill(Palette.ink).frame(width: 12, height: 12)
                        .offset(x: min(max(0, width * position - 6), width - 12))
                }
                .frame(height: 12)
            }
            .frame(height: 12)
            .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.price(low, currency)).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.7)
                    Text("Mínima").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Space.sm)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Fmt.price(high, currency)).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.7)
                    Text("Máxima").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
