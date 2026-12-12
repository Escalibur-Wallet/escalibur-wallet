@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// O cartao "Leitura do contrato" (`ContractReading`): cada achado com a sua frase, nenhuma
/// frase com palavra que aprove (em nenhum idioma do catalogo), `info` e `nothingFound` na
/// mesma cara, vermelho so com `high`, erro nunca como "nada encontrado" e o pior veredito
/// da sessao que nao cai sem explicacao. Sem rede.
@Suite("Leitura do contrato: o cartao da tela")
struct ContractReadingCardTests {
    static let address = try! EVMAddress("0x4444444444444444444444444444444444444444")
    static let key = try! SolanaPublicKey(base58: "So11111111111111111111111111111111111111112")
    static let base = Chain.find("base")!
    static let bnb = Chain.find("bnb")!

    @Test("C6: token fora da lista em rede sem leitura ganha o cartao fixo em Atencao; lista, nativa e redes com leitura, nao")
    func unreadNetworks() async throws {
        func token(_ chain: String, _ kind: Asset.Kind, _ origin: Asset.Origin?) -> Asset {
            Asset(chainID: chain, kind: kind, symbol: "TKN", name: "Token", decimals: 6, coingeckoID: nil, isStablecoin: false, origin: origin)
        }
        let tron = token("tron", .token(contract: "TXLAQ63Xg1NAzckPwKHvzw7CSEmLMEqcdj"), .discovered)
        let stellar = token("stellar", .issued(code: "AQUA", issuer: "GBNZILSTVQZ4R7IKQDGHYGY2QXL5QOFJYQMXPKWRRM5PAV7Y4M67AQUA"), .custom)
        for asset in [tron, stellar] {
            let card = try #require(ContractReading.unreadCard(asset))
            #expect(card.phase == .done && card.tone == .caution && !card.canRetry && !card.blocksAdding && card.saleTest == nil)
            #expect(card.message?.isEmpty == false && card.lines.isEmpty)
            #expect(ContractReading.shows(asset) && !ContractReading.supports(asset))
            // Lendo ou lido, e sempre o cartao fixo, sem ir a rede.
            #expect(ContractReading.reading(asset) == card)
            #expect(await ContractReading.read(asset, flaggedBySource: false) == card)
        }
        let evm = token("base", .token(contract: Self.address.checksummed), .discovered)
        #expect(ContractReading.unreadCard(evm) == nil && ContractReading.shows(evm))
        #expect(ContractReading.unreadCard(.native(.tron)) == nil && !ContractReading.shows(.native(.tron)))
        for listed in TokenRegistry.tokens where !ContractReading.supports(listed) {
            #expect(ContractReading.unreadCard(listed) == nil, "\(listed.id)")
        }
    }

    static func test(buy: Int = 0, sell: Int? = 0, seconds: UInt64 = 240, recognizable: Bool = false,
                     direct: EVMSellOutcome.RouteSale = .passed) -> EVMSaleTest {
        EVMSaleTest(buyTaxBps: buy, routerSellTaxBps: sell, direct: direct, block: 1,
                    testedValue: BigUInt(12_500_000_000_000_000), soldPerMillion: 990_000, secondsBetween: seconds, recognizable: recognizable)
    }

    /// Um exemplo de cada achado, cobrindo todas as linhas da tabela de regras.
    static let samples: [ContractRisk.Finding] = [
        .flaggedBySource, .noCode, .delegatedAccount(to: address), .delegatedToken(to: address), .unsupportedCode,
        .missingTokenFunctions(missing: ["transfer(address,uint256)"]), .noRecognizedFunctions, .selfDestruct, .callCode, .delegateCall,
        .upgradeableProxy(kind: .eip1967, implementation: address, admin: address),
        .upgradeableProxy(kind: .eip1967, implementation: address, admin: nil),
        .minimalClone(implementation: address, fixed: true), .minimalClone(implementation: address, fixed: false),
        .implementationMissing(address), .implementationUnconfirmed(nil), .malformedProxySlot(slot: [1, 2]),
        .paused, .ownerRenounced, .owner(address), .zeroSupply, .probeUnread(signature: "paused()"),
        .mintAuthority(key), .freezeAuthority(key), .transferFeeAuthority(key), .pauseAuthority(key), .transferHookAuthority(key),
        .token2022(.transferFee(basisPoints: 150, maximumFee: BigUInt(1))), .token2022(.permanentDelegate), .token2022(.transferHook),
        .token2022(.nonTransferable), .token2022(.defaultAccountStateFrozen), .token2022(.paused), .token2022(.unknown("x")),
        .sellReverted, .buyReverted,
        .transferTax(buyBps: 0, sellBps: 0, roundTripBps: 0), .transferTax(buyBps: 600, sellBps: 600, roundTripBps: 1_164),
        .transferTax(buyBps: 3_000, sellBps: 4_000, roundTripBps: 5_800),
        .sellOnlyThroughRouter, .sellLimitedInTest, .tokenReadBroken, .simulationRecognizable, .directSaleUntested, .readsBlockData,
        .delegateCallWithoutProxy,
    ] + EVMOwnerPower.allCases.map { .ownerPower($0, signatures: ["x()"]) }
        + [EVMSellUnavailable.noRouterOnNetwork, .notTestedOnNetwork, .noKnownPool, .lowLiquidity, .amountTooSmall, .providerUnsupported,
           .providersDisagree, .timedOut, .readFailed, .notRun, .saleRoundBroke].map { .saleNotSimulated($0) }

    @Test("os exemplos cobrem todos os achados da tabela")
    func samplesCoverEveryTag() {
        #expect(Set(Self.samples.map(\.tag)) == Set(ContractRisk.Tag.allCases))
    }

    @Test("cada achado tem uma frase, na lista e fora dela")
    func everyFindingHasText() {
        for finding in Self.samples {
            for listed in [false, true] {
                let text = ContractReading.text(finding, listed: listed)
                #expect(text.count > 8, "\(finding)")
                #expect(text.hasSuffix("."), "\(finding)")
            }
        }
        #expect(ContractReading.text(.ownerRenounced, listed: false) == "O contrato diz que não tem dono; ele pode ter outro controle.")
        #expect(ContractReading.text(.ownerPower(.blocklist, signatures: []), listed: false) == "O dono pode bloquear a sua carteira de vender.")
        #expect(ContractReading.text(.freezeAuthority(Self.key), listed: true) == "O emissor pode congelar saldos.")
        #expect(ContractReading.text(.owner(Self.address), listed: false) == "O contrato tem dono: 0x4444\u{2026}4444.")
    }

    // MARK: Cores

    @Test("vermelho so com high; info e nothingFound na mesma cara neutra")
    func toneFollowsVerdict() {
        for finding in Self.samples {
            for subject in [ContractRisk.Subject.token(listed: false), .token(listed: true)] {
                let risk = ContractRisk(findings: [finding], subject: subject)
                guard case .token(let listed) = subject else { continue }
                let card = ContractReading.card(risk, chain: Self.base, listed: listed)
                #expect((card.tone == .high) == (risk.verdict == .high), "\(finding) \(subject)")
                #expect(card.blocksAdding == (risk.verdict == .high))
                #expect((card.gate != nil) == (risk.verdict == .high))
                if risk.verdict == .info { #expect(card.tone == .neutral) }
                for (item, line) in zip(risk.items, card.lines) where item.level == .info { #expect(line.tone == .neutral) }
                #expect(!card.lines.contains { $0.tone == .high } || risk.verdict == .high)
            }
        }
        let info = ContractReading.card(ContractRisk(findings: [.owner(Self.address)], subject: .token(listed: true)), chain: Self.base, listed: true)
        let nothing = ContractReading.card(ContractRisk(findings: [], subject: .token(listed: true)), chain: Self.base, listed: true)
        #expect(info.tone == nothing.tone)
        #expect(info.tone == .neutral)
        #expect(info.phase == nothing.phase)
    }

    @Test("token da lista nunca fica vermelho e diz os poderes como informacao")
    func listedTokenIsInformation() {
        let usdc = ContractRisk(findings: [.ownerPower(.blocklist, signatures: []), .upgradeableProxy(kind: .eip1967, implementation: nil, admin: Self.address)],
                                subject: .token(listed: true))
        let card = ContractReading.card(usdc, chain: Self.base, listed: true)
        #expect(card.tone == .neutral)
        #expect(card.title == "Para saber")
        #expect(card.lines.map(\.text) == ["O emissor pode bloquear carteiras.", "O código deste token pode ser trocado."])
        #expect(card.message == nil)
        #expect(card.saleTest?.lines == ["A venda não foi testada nesta leitura."])
        #expect(card.saleTest?.rows.isEmpty == true)
    }

    @Test("nothingFound diz o limite, sem titulo de aprovacao")
    func nothingFoundSaysTheLimit() {
        let card = ContractReading.card(ContractRisk(findings: [], subject: .token(listed: true)), chain: Self.base, listed: true)
        #expect(card.title == "Nenhum sinal nesta leitura")
        #expect(card.message == "Ela confere só alguns sinais. Golpes que impedem a venda ou cobram taxa escondida podem não aparecer.")
        #expect(card.lines.isEmpty)
        #expect(card.saleTest?.lines == ["A venda não foi testada nesta leitura."])
    }

    // MARK: Venda testada

    static func rows(_ card: ContractReadingCard) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (card.saleTest?.rows ?? []).map { ($0.label, $0.value) })
    }

    @Test("venda testada e dado em linhas, com a ressalva sempre no painel, e nunca clareia")
    func soldIsData() {
        let sale = EVMSellOutcome.sold(Self.test(buy: 0, sell: 250, seconds: 300, recognizable: true))
        let sold = ContractRisk(findings: ContractRisk.saleFindings(sale, listed: false), subject: .token(listed: false), sale: sale)
        let card = ContractReading.card(sold, chain: Self.base, listed: false)
        #expect(card.tone == .caution)
        #expect(card.title == "Atenção")
        #expect(card.message == nil)
        let test = card.saleTest
        #expect(test?.title == "Teste de compra e venda")
        #expect(test?.detail == "Feito agora pela Uniswap V2, com um valor pequeno.")
        #expect(test?.rows.map(\.label) == ["Valor testado", "Entre compra e venda", "Taxa na compra", "Taxa na venda"])
        #expect(Self.rows(card) == ["Valor testado": "0,0125 ETH", "Entre compra e venda": "5 min", "Taxa na compra": "0%", "Taxa na venda": "2,5%"])
        #expect(test?.caveatLead == "Este teste não garante a sua venda.")
        #expect(test?.caveat == "Compras maiores, vendas mais tarde ou por outro caminho podem ser barradas.")
        #expect(test?.lines == ["Nesta rede o contrato consegue reconhecer o teste."])
        // A taxa ate 10% e o reconhecer o teste estao no painel: nao repetem nos achados.
        #expect(!card.lines.contains { $0.text.contains("reconhecer o teste") })
        #expect(!card.lines.contains { $0.text.contains("em taxas") })

        let bnb = ContractReading.card(sold, chain: Self.bnb, listed: false)
        #expect(bnb.saleTest?.detail?.contains("PancakeSwap V2") == true)
        #expect(Self.rows(bnb)["Valor testado"]?.hasSuffix("BNB") == true)

        let quick = EVMSellOutcome.sold(Self.test(sell: nil, seconds: 40))
        let quickCard = ContractReading.card(ContractRisk(findings: ContractRisk.saleFindings(quick, listed: false), subject: .token(listed: false), sale: quick),
                                             chain: Self.base, listed: false)
        #expect(Self.rows(quickCard)["Entre compra e venda"] == "40 s")
        #expect(Self.rows(quickCard)["Taxa na venda"] == "Não deu para medir")

        // Venda por outro caminho nao testada: no painel, e o veredito continua cautela.
        let direct = EVMSellOutcome.sold(Self.test(direct: .notChecked))
        let directCard = ContractReading.card(ContractRisk(findings: ContractRisk.saleFindings(direct, listed: false), subject: .token(listed: false),
                                                           sale: direct), chain: Self.base, listed: false)
        #expect(directCard.tone == .caution)
        #expect(directCard.saleTest?.lines.contains("A venda por outro caminho não foi testada.") == true)
        #expect(!directCard.lines.contains { $0.text.contains("outro caminho") })
    }

    @Test("taxa alta medida fica nos achados, no tom dela, e os numeros no painel")
    func highTaxIsALine() {
        let sale = EVMSellOutcome.sold(Self.test(buy: 3_000, sell: 4_000))
        let risk = ContractRisk(findings: ContractRisk.saleFindings(sale, listed: false), subject: .token(listed: false), sale: sale)
        let card = ContractReading.card(risk, chain: Self.base, listed: false)
        #expect(card.tone == .high)
        #expect(card.lines.first?.text == "No teste, a compra e a venda juntas perderam 58% em taxas.")
        #expect(card.lines.first?.tone == .high)
        #expect(card.lines.first?.spoken == "Grave. No teste, a compra e a venda juntas perderam 58% em taxas.")
        #expect(Self.rows(card)["Taxa na compra"] == "30%")
        #expect(Self.rows(card)["Taxa na venda"] == "40%")
    }

    @Test("venda nao testada diz o motivo no painel, nunca falhou; venda barrada nao tem painel")
    func untestedSaysWhy() {
        let risk = ContractRisk(findings: [.saleNotSimulated(.noKnownPool)], subject: .token(listed: false), sale: .unavailable(.noKnownPool))
        let card = ContractReading.card(risk, chain: Self.base, listed: false)
        #expect(card.tone == .caution)
        #expect(card.lines.isEmpty)
        #expect(card.message == nil)
        #expect(card.saleTest?.lines == ["Venda não testada: não achamos um par conhecido para este token."])
        #expect(card.saleTest?.caveat == nil)
        let solana = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.notTestedOnNetwork)], subject: .token(listed: false)),
                                          chain: Chain.find("solana"), listed: false)
        #expect(solana.tone == .caution)
        #expect(solana.saleTest?.lines == ["Nesta rede a venda não é testada."])
        let reverted = ContractReading.card(ContractRisk(findings: [.sellReverted], subject: .token(listed: false), sale: .sellReverted),
                                            chain: Self.base, listed: false)
        #expect(reverted.saleTest == nil)
        // A rodada da venda quebrada pelo token (achado A1, 01/12/2026): o cartao da venda barrada, nunca o "nao testada".
        let broke = EVMSellOutcome.unavailable(.saleRoundBroke)
        let brokeCard = ContractReading.card(ContractRisk(findings: ContractRisk.saleFindings(broke, listed: false), subject: .token(listed: false), sale: broke),
                                             chain: Self.base, listed: false)
        #expect(brokeCard == reverted)
        #expect(!ContractReading.hidesSaleTestPanel(.saleRoundBroke))
        #expect(ContractReading.text(.saleRoundBroke) == ContractReading.text(.sellReverted, listed: false))
        // Mesmo montado a mao como "nao testada", nao abre painel.
        let byHand = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.saleRoundBroke)], subject: .token(listed: false), sale: broke),
                                          chain: Self.base, listed: false)
        #expect(byHand.saleTest == nil)
    }

    @Test("pouca liquidez esconde so o painel; o veredito, o aceite e o bloqueio nao mudam")
    func lowLiquidityHidesOnlyThePanel() {
        #expect(ContractReading.hidesSaleTestPanel(.lowLiquidity))
        // A rede que nao respondeu direito tambem esconde (pedido do dono, 01/12/2026): `readFailedHidesOnlyThePanel`.
        #expect(ContractReading.hidesSaleTestPanel(.readFailed))
        let others: [EVMSellUnavailable] = [.noRouterOnNetwork, .notTestedOnNetwork, .noKnownPool, .amountTooSmall, .providerUnsupported,
                                            .providersDisagree, .timedOut, .notRun]
        for reason in others {
            #expect(!ContractReading.hidesSaleTestPanel(reason))
            let card = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(reason)], subject: .token(listed: false), sale: .unavailable(reason)),
                                            chain: Self.base, listed: false)
            #expect(card.saleTest?.lines == [ContractReading.text(reason)])
        }
        // Fora da lista, so a venda nao testada: continua em Atencao, sem o painel, com a frase curta no lugar.
        let only = ContractRisk(findings: [.saleNotSimulated(.lowLiquidity)], subject: .token(listed: false), sale: .unavailable(.lowLiquidity))
        #expect(only.verdict == .caution)
        let card = ContractReading.card(only, chain: Self.base, listed: false)
        #expect(card.tone == .caution && card.title == "Atenção")
        #expect(card.saleTest == nil)
        #expect(card.lines.isEmpty)
        #expect(card.message == "A venda não foi testada nesta leitura.")
        #expect(!card.blocksAdding && card.gate == nil && card.riskConsent == nil)
        // Pouca liquidez e outro achado (reataque de 30/11/2026, M1): os achados ficam, e a venda nao testada vem depois deles,
        // em Atencao, no cartao do token e na revisao da troca. Sem ela, o cartao ficava mais limpo que o de um token testado.
        let withOwner = ContractRisk(findings: [.saleNotSimulated(.lowLiquidity), .ownerPower(.mint, signatures: [])],
                                     subject: .token(listed: false), sale: .unavailable(.lowLiquidity))
        for purchase: BigUInt? in [nil, BigUInt(100_000_000_000_000_000)] {
            let owned = ContractReading.card(withOwner, chain: Self.base, listed: false, purchase: purchase)
            #expect(owned.tone == ContractReading.tone(withOwner.verdict))
            #expect(owned.saleTest == nil && owned.message == nil)
            #expect(owned.lines.map(\.text) == ["O dono pode criar mais tokens.", "A venda não foi testada nesta leitura."])
            #expect(owned.lines.last?.tone == .caution)
        }
        // Risco alto continua risco alto, com o aceite e o bloqueio, e a venda nao testada tambem fica.
        let high = ContractRisk(findings: [.saleNotSimulated(.lowLiquidity), .selfDestruct], subject: .token(listed: false),
                                sale: .unavailable(.lowLiquidity))
        let red = ContractReading.card(high, chain: Self.base, listed: false)
        #expect(red.tone == .high && red.blocksAdding && red.gate != nil && red.riskConsent != nil && red.saleTest == nil)
        #expect(red.lines.last?.text == "A venda não foi testada nesta leitura." && red.message == nil)
        // Na lista: "Para saber", sem o painel, com a frase curta.
        let listed = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.lowLiquidity)], subject: .token(listed: true),
                                                       sale: .unavailable(.lowLiquidity)), chain: Self.base, listed: true)
        #expect(listed.tone == .neutral && listed.saleTest == nil && listed.message == "A venda não foi testada nesta leitura.")
        // Na lista com outro achado: a mesma linha depois dele, neutra como ele.
        let listedOwner = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.lowLiquidity), .ownerPower(.mint, signatures: [])],
                                                            subject: .token(listed: true), sale: .unavailable(.lowLiquidity)),
                                               chain: Self.base, listed: true)
        #expect(listedOwner.saleTest == nil && listedOwner.message == nil)
        #expect(listedOwner.lines.last == .init(text: "A venda não foi testada nesta leitura.", tone: .neutral))
        #expect(listedOwner.lines.count == 2)
        // A linha entra no lugar dela na ordem do mais grave ao mais leve: antes do achado so para saber, nao no fim.
        let ordered = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.lowLiquidity), .ownerPower(.mint, signatures: []), .ownerRenounced],
                                                        subject: .token(listed: false), sale: .unavailable(.lowLiquidity)),
                                           chain: Self.base, listed: false)
        #expect(ordered.lines.map(\.text) == ["O dono pode criar mais tokens.", "A venda não foi testada nesta leitura.",
                                              "O contrato diz que não tem dono; ele pode ter outro controle."])
        #expect(ordered.lines.map(\.tone) == [.caution, .caution, .neutral])
        let lightOnly = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.lowLiquidity), .ownerRenounced],
                                                          subject: .token(listed: false), sale: .unavailable(.lowLiquidity)),
                                             chain: Self.base, listed: false)
        #expect(lightOnly.lines.map(\.text) == ["A venda não foi testada nesta leitura.", "O contrato diz que não tem dono; ele pode ter outro controle."])
        // Outro motivo de venda nao testada continua no painel, sem linha a mais.
        let pool = ContractReading.card(ContractRisk(findings: [.saleNotSimulated(.noKnownPool), .ownerPower(.mint, signatures: [])],
                                                     subject: .token(listed: false), sale: .unavailable(.noKnownPool)),
                                        chain: Self.base, listed: false)
        #expect(pool.lines.map(\.text) == ["O dono pode criar mais tokens."] && pool.saleTest != nil)
    }

    @Test("rede que nao respondeu direito esconde so o painel; a venda nao testada, o veredito e o aceite ficam")
    func readFailedHidesOnlyThePanel() {
        let notTested = "A venda não foi testada nesta leitura."
        // Cada leitura com `readFailed` contra a mesma com `timedOut`, que tem a mesma regra no `ContractRisk` e ainda mostra o
        // painel: o veredito, a cor, o titulo, o aceite e o bloqueio sao os de antes; so o painel sai.
        func pair(_ others: [ContractRisk.Finding], listed: Bool,
                  purchase: BigUInt? = nil) -> (hidden: ContractReadingCard, shown: ContractReadingCard, verdict: ContractRisk.Verdict) {
            let failed = ContractRisk(findings: [.saleNotSimulated(.readFailed)] + others, subject: .token(listed: listed), sale: .unavailable(.readFailed))
            let timed = ContractRisk(findings: [.saleNotSimulated(.timedOut)] + others, subject: .token(listed: listed), sale: .unavailable(.timedOut))
            #expect(failed.verdict == timed.verdict)
            return (ContractReading.card(failed, chain: Self.base, listed: listed, purchase: purchase),
                    ContractReading.card(timed, chain: Self.base, listed: listed, purchase: purchase), failed.verdict)
        }
        func same(_ a: ContractReadingCard, _ b: ContractReadingCard, _ verdict: ContractRisk.Verdict) {
            #expect(a.tone == b.tone && a.tone == ContractReading.tone(verdict))
            #expect(a.title == b.title)
            #expect(a.riskConsent == b.riskConsent && a.gate == b.gate && a.blocksAdding == b.blocksAdding)
            #expect(b.saleTest?.lines == [ContractReading.text(.timedOut)])
            #expect(a.saleTest == nil)
        }

        // Fora da lista, so a venda nao testada: Atencao, sem o painel, com a frase curta embaixo do titulo.
        for purchase: BigUInt? in [nil, BigUInt(100_000_000_000_000_000)] {
            let only = pair([], listed: false, purchase: purchase)
            same(only.hidden, only.shown, only.verdict)
            #expect(only.verdict == .caution && only.hidden.title == "Atenção")
            #expect(only.hidden.lines.isEmpty && only.hidden.message == notTested)
            #expect(only.hidden.riskConsent == nil && !only.hidden.blocksAdding && only.hidden.gate == nil)
        }
        // Com outro achado: a linha da venda nao testada fica entre os achados, no tom dela, e o leitor de tela diz o nivel.
        let owned = pair([.ownerPower(.mint, signatures: [])], listed: false)
        same(owned.hidden, owned.shown, owned.verdict)
        #expect(owned.hidden.message == nil)
        #expect(owned.hidden.lines.map(\.text) == ["O dono pode criar mais tokens.", notTested])
        #expect(owned.hidden.lines.last?.tone == .caution)
        #expect(owned.hidden.lines.last?.spoken == "Atenção. " + notTested)
        #expect(owned.shown.lines.map(\.text) == ["O dono pode criar mais tokens."])
        // Risco alto continua risco alto, com o aceite e o bloqueio, e a linha tambem fica.
        let high = pair([.selfDestruct], listed: false)
        same(high.hidden, high.shown, high.verdict)
        #expect(high.verdict == .high && high.hidden.riskConsent != nil && high.hidden.blocksAdding && high.hidden.gate != nil)
        #expect(high.hidden.lines.last?.text == notTested && high.hidden.message == nil)
        // Na lista: "Para saber", sem o painel, com a frase curta.
        let listed = pair([], listed: true)
        same(listed.hidden, listed.shown, listed.verdict)
        #expect(listed.hidden.tone == .neutral && listed.hidden.message == notTested && listed.hidden.lines.isEmpty)
    }

    // MARK: Lendo, erro e a pior leitura da sessao

    @Test("lendo e erro nunca dizem nada encontrado; fora da lista, o erro e cautela")
    func readingAndFailure() {
        let reading = ContractReading.readingCard(worst: nil, listed: false)
        #expect(reading.phase == .reading)
        #expect(reading.tone == .neutral)
        #expect(reading.title == "Lendo o contrato")
        #expect(reading.spinsInMark && reading.showsSkeleton)
        let failed = ContractReading.failedCard(worst: nil, listed: false)
        #expect(failed.phase == .failed)
        #expect(failed.canRetry)
        #expect(failed.retryTitle == "Tentar de novo")
        #expect(failed.title == "Não deu para ler agora")
        #expect(failed.message == "Sem a leitura, este token fica em Atenção.")
        #expect(failed.tone == .caution)
        let listedFailed = ContractReading.failedCard(worst: nil, listed: true)
        #expect(listedFailed.tone == .neutral)
        #expect(listedFailed.message == nil)
        #expect(!failed.blocksAdding)
    }

    @Test("o pior veredito da sessao nao cai sem explicacao, e fica so na memoria")
    func worstStays() async {
        let memory = ContractReadingMemory()
        let high = ContractRisk(findings: [.sellReverted], subject: .token(listed: false), sale: .sellReverted)
        let caution = ContractRisk(findings: [.saleNotSimulated(.timedOut)], subject: .token(listed: false), sale: .unavailable(.timedOut))
        #expect(memory.record("base:x", high) == nil)
        let previous = memory.record("base:x", caution)
        #expect(previous == high)
        let card = ContractReading.card(caution, chain: Self.base, listed: false, previous: previous)
        #expect(card.tone == .high)
        #expect(card.note != nil)
        #expect(card.lines.map(\.text) == ["A venda foi barrada no teste."])
        // Lendo de novo e erro: a faixa fica no tom da pior, com o porque.
        let again = ContractReading.readingCard(worst: memory.worstSeen("base:x"), listed: false)
        #expect(again.tone == .high)
        #expect(again.title == "Risco alto")
        #expect(again.message == "Lendo de novo. Leva alguns segundos.")
        #expect(!again.spinsInMark && !again.showsSkeleton)
        let failed = ContractReading.failedCard(worst: memory.worstSeen("base:x"), listed: false)
        #expect(failed.tone == .high)
        #expect(failed.note != nil)
        #expect(failed.blocksAdding)
        // Outro token nao herda.
        #expect(memory.worstSeen("base:y") == nil)
        // Uma leitura igual ou mais grave substitui.
        #expect(memory.record("base:x", high) == nil)
    }

    // MARK: Troca e envio

    @Test("na troca, compra maior que o testado diz isso na faixa; aceite proprio so com risco alto")
    func tradePurchase() {
        let sale = EVMSellOutcome.sold(Self.test(buy: 0, sell: 100))
        let risk = ContractRisk(findings: ContractRisk.saleFindings(sale, listed: false), subject: .token(listed: false), sale: sale)
        let bigger = ContractReading.card(risk, chain: Self.base, listed: false, purchase: BigUInt(50_000_000_000_000_000))
        #expect(bigger.saleTest?.rows.map(\.label) == ["Valor testado", "Esta compra", "Entre compra e venda", "Taxa na compra", "Taxa na venda"])
        #expect(Self.rows(bigger)["Esta compra"] == "0,05 ETH, maior que o testado")
        let smaller = ContractReading.card(risk, chain: Self.base, listed: false, purchase: BigUInt(1_000_000_000_000_000))
        #expect(Self.rows(smaller)["Esta compra"] == nil)
        #expect(bigger.riskConsent == nil)
        let high = ContractReading.card(ContractRisk(findings: [.sellReverted], subject: .token(listed: false), sale: .sellReverted),
                                        chain: Self.base, listed: false)
        // A venda barrada no teste: a troca nao compra, sem caixa de aceite (pedido do dono em 08/12/2026).
        #expect(high.riskConsent == nil)
        #expect(high.refusesTrade == "No teste da carteira, a venda deste token foi barrada. A troca não compra token que não se consegue vender.")
        // Outro risco alto, sem a venda barrada: o aceite de antes continua.
        let other = ContractReading.card(ContractRisk(findings: [.selfDestruct], subject: .token(listed: false), sale: sale), chain: Self.base,
                                         listed: false)
        #expect(other.tone == .high && other.riskConsent == "Entendo que a leitura deu risco alto neste token e que posso não conseguir vender."
            && other.refusesTrade == nil)
        // Na lista, a venda barrada so avisa.
        #expect(ContractReading.card(ContractRisk(findings: [.sellReverted], subject: .token(listed: true), sale: .sellReverted),
                                     chain: Self.base, listed: true).refusesTrade == nil)
        // Erro de leitura na troca: ambar, sem aceite.
        let failed = ContractReading.failedCard(worst: nil, listed: false)
        #expect(failed.tone == .caution)
        #expect(failed.riskConsent == nil)
    }

    @Test("valor da compra na moeda da rede")
    func nativeEquivalent() {
        let eth = Asset.native(Self.base)
        #expect(ContractReading.nativeEquivalent(amount: BigUInt(5), sell: eth, chain: Self.base, sellPrice: nil, nativePrice: nil) == BigUInt(5))
        let usdc = TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" }!
        // 3.000 USDC a 1, com o ETH a 3.000: 1 ETH.
        let wei = ContractReading.nativeEquivalent(amount: BigUInt(3_000_000_000), sell: usdc, chain: Self.base, sellPrice: 1, nativePrice: 3_000)
        #expect(wei.map { $0 > BigUInt(999_000_000_000_000_000) && $0 < BigUInt(1_001_000_000_000_000_000) } == true)
        #expect(ContractReading.nativeEquivalent(amount: BigUInt(1), sell: usdc, chain: Self.base, sellPrice: nil, nativePrice: 3_000) == nil)
    }

    @Test("destino de envio: o aviso de contrato vira achado e nunca some, piso de cautela, nunca bloqueia")
    func destination() {
        let contract = "O destino é um contrato, não uma carteira comum."
        let safe = ContractRisk(findings: [.delegateCallWithoutProxy, .owner(Self.address)], subject: .destination)
        let card = ContractReading.destinationCard(safe)
        #expect(card.tone == .caution)
        #expect(card.title == "Atenção")
        #expect(card.heading == "Contrato de destino")
        #expect(card.lines.first == .init(text: contract, tone: .caution))
        #expect(card.lines.count == 3)
        let risky = ContractRisk(findings: [.selfDestruct, .upgradeableProxy(kind: .eip1967, implementation: nil, admin: Self.address),
                                            .ownerPower(.blocklist, signatures: []), .paused, .owner(Self.address)], subject: .destination)
        let warn = ContractReading.destinationCard(risky)
        #expect(warn.tone == .high)
        let texts = warn.lines.map(\.text)
        #expect(texts.first == "O contrato pode se apagar da rede.")
        #expect(texts[1] == contract)
        #expect(texts.contains("O código deste contrato pode ser trocado."))
        #expect(texts.contains("O contrato tem funções que só o dono usa."))
        #expect(texts.contains("O contrato está pausado agora."))
        #expect(warn.lines.last?.tone == .neutral)
        #expect(!warn.lines.contains { $0.text.contains("token") })
        #expect(warn.gate == nil && warn.riskConsent == nil && warn.retryTitle == nil && warn.saleTest == nil)
        let failed = ContractReading.destinationFailed
        #expect(failed.tone == .caution)
        #expect(failed.title == "Não deu para ler agora")
        #expect(failed.lines.map(\.text) == [contract])
        #expect(failed.retryTitle == nil)
        let reading = ContractReading.destinationReading
        #expect(reading.lines.map(\.text) == [contract])
        #expect(reading.spinsInMark && !reading.showsSkeleton)
    }

    // MARK: Palavras

    /// Todos os textos que o cartao pode mostrar, em portugues.
    static func everyText() -> [String] {
        var out: [String] = []
        for finding in samples { out += [ContractReading.text(finding, listed: false), ContractReading.text(finding, listed: true)] }
        let sales: [EVMSellOutcome] = [.sold(test()), .sold(test(sell: nil)), .sold(test(recognizable: true, direct: .notChecked)), .sellLimitedInTest(test())]
        for sale in sales {
            for chain in [base, bnb] {
                let risk = ContractRisk(findings: ContractRisk.saleFindings(sale, listed: false), subject: .token(listed: false), sale: sale)
                let card = ContractReading.card(risk, chain: chain, listed: false, purchase: BigUInt.power(of: 10, 20))
                guard let test = card.saleTest else { continue }
                out += [test.title] + [test.detail, test.caveatLead, test.caveat].compactMap { $0 } + test.lines
                // Os rotulos, e os valores que sao texto (os numeros nao sao chave do catalogo).
                out += test.rows.map(\.label)
                out += test.rows.map(\.value).filter { $0.contains("maior") || $0.contains("medir") }
            }
        }
        let cards = [
            ContractReading.readingCard(worst: nil, listed: false),
            ContractReading.failedCard(worst: nil, listed: false),
            ContractReading.failedCard(worst: ContractRisk(findings: [.sellReverted], subject: .token(listed: false)), listed: false),
            ContractReading.card(ContractRisk(findings: [], subject: .token(listed: true)), chain: base, listed: true),
            ContractReading.card(ContractRisk(findings: [.owner(address)], subject: .token(listed: true)), chain: base, listed: true),
            ContractReading.card(ContractRisk(findings: [.paused], subject: .token(listed: false)), chain: base, listed: false),
            ContractReading.card(ContractRisk(findings: [.sellReverted], subject: .token(listed: false)), chain: base, listed: false,
                                 previous: ContractRisk(findings: [.sellReverted], subject: .token(listed: false))),
        ]
        for finding in samples { out.append(ContractReading.destinationText(finding)) }
        let bigger = ContractReading.card(ContractRisk(findings: ContractRisk.saleFindings(.sold(test()), listed: false), subject: .token(listed: false),
                                                       sale: .sold(test())), chain: base, listed: false, purchase: BigUInt.power(of: 10, 20))
        out += [bigger.title]
        let destination = ContractReading.destinationCard(ContractRisk(findings: [.selfDestruct], subject: .destination))
        for card in [destination, ContractReading.destinationFailed, ContractReading.destinationReading] {
            out += [card.title, card.heading] + [card.message].compactMap { $0 } + card.lines.map(\.text)
        }
        out += [ContractReading.readingCard(worst: ContractRisk(findings: [.sellReverted], subject: .token(listed: false)), listed: false).message!]
        out += ["Grave."]
        for card in cards {
            out += [card.title, card.heading] + [card.message, card.note, card.retryTitle].compactMap { $0 } + card.lines.map(\.text)
            if let test = card.saleTest { out += [test.title] + test.lines }
            if let gate = card.gate { out += [gate.decline, gate.proceed, gate.confirmTitle, gate.confirmMessage, gate.confirmAction] }
            if let consent = card.riskConsent { out.append(consent) }
        }
        return out
    }

    /// O que nenhum texto do cartao pode dizer, por idioma (minusculas). Nas linguas com
    /// espaco entre palavras, palavra inteira.
    static let forbidden: [String: [String]] = [
        "pt": ["seguro", "segura", "verificad", "aprovad", "auditad", "confiável", "confiavel", "sem risco", "pode vender", "sem taxa", "não é golpe", "golpe confirmado"],
        "en": ["safe", "verified", "approved", "audited", "trusted", "trustworthy", "no risk", "risk-free", "can sell", "no fee", "no tax", "not a scam", "confirmed scam"],
        "es": ["seguro", "segura", "verificad", "aprobad", "auditad", "confiable", "sin riesgo", "puede vender", "sin comisión", "no es estafa", "estafa confirmada"],
        "fr": ["sûr", "sécuris", "vérifié", "approuvé", "audité", "fiable", "sans risque", "peut vendre", "sans frais", "pas une arnaque", "arnaque confirmée"],
        "de": ["sicher", "verifiziert", "geprüft", "genehmigt", "auditiert", "vertrauenswürdig", "ohne risiko", "risikofrei", "kann verkaufen", "keine gebühr", "kein betrug", "bestätigter betrug"],
        "hi": ["सुरक्षित", "सत्यापित", "वेरिफ़ाइड", "स्वीकृत", "ऑडिट", "भरोसेमंद", "विश्वसनीय", "जोखिम नहीं", "बेच सकते", "कोई शुल्क नहीं", "स्कैम नहीं"],
        "zh-Hans": ["安全", "验证", "批准", "审计", "可信", "无风险", "可以卖", "无手续费", "不是骗局", "不是诈骗", "确认是诈骗"],
        "ja": ["安全", "検証", "認証済", "承認", "監査", "信頼", "リスクなし", "売却できます", "手数料なし", "詐欺ではありません"],
        "ko": ["안전", "검증", "인증된", "승인", "감사를 받", "신뢰", "위험 없", "팔 수 있습니다", "수수료 없", "사기가 아닙"],
        "tr": ["güvenli", "doğrulan", "onaylı", "onaylan", "denetlen", "güvenilir", "risksiz", "satabilirsin", "ücretsiz", "dolandırıcılık değil"],
        "id": ["aman", "terverifikasi", "disetujui", "diaudit", "tepercaya", "terpercaya", "tanpa risiko", "bisa dijual", "tanpa biaya", "bukan penipuan"],
        "vi": ["an toàn", "xác minh", "phê duyệt", "kiểm toán", "đáng tin", "không rủi ro", "có thể bán", "miễn phí", "không phải lừa đảo"],
        "ar": ["آمن", "موثّق", "موثق", "التحقق", "معتمد", "مدقق", "موثوق", "بلا مخاطر", "يمكنك البيع", "بدون رسوم", "ليس احتيال"],
    ]

    static let spaced: Set<String> = ["pt", "en", "es", "fr", "de", "tr", "id", "vi"]

    static func says(_ text: String, _ word: String, spaced: Bool) -> Bool {
        let lower = text.lowercased()
        guard spaced else { return lower.contains(word) }
        let pattern = "(^|[^\\p{L}])" + NSRegularExpression.escapedPattern(for: word)
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    /// As traducoes do catalogo do app para um texto montado: a chave que casa com ele
    /// (campos `%@` e `%lld` valem qualquer coisa).
    static func catalog() throws -> [String: [String: String]] {
        let path = caminhoNoAparelho(URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../App/EscaliburWallet/Resources/Localizable.xcstrings").standardized.path)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: Any]
        let strings = json["strings"] as! [String: [String: Any]]
        var out: [String: [String: String]] = [:]
        // Chave sem letra ("%@", "%@ %@") casa com qualquer frase e vai igual em todo idioma: fica de fora.
        let letters = try! NSRegularExpression(pattern: "\\p{L}")
        for (key, entry) in strings where entry["extractionState"] as? String != "stale" {
            let literal = key.replacingOccurrences(of: "%(\\d+\\$)?(@|lld|llu|d)", with: "", options: .regularExpression)
            guard letters.firstMatch(in: literal, range: NSRange(literal.startIndex..., in: literal)) != nil else { continue }
            var values: [String: String] = [:]
            for (language, localization) in entry["localizations"] as? [String: [String: Any]] ?? [:] {
                if let unit = localization["stringUnit"] as? [String: Any], let value = unit["value"] as? String { values[language] = value }
            }
            out[key] = values
        }
        return out
    }

    static func matches(_ key: String, _ text: String) -> Bool {
        let field = try! NSRegularExpression(pattern: "%(\\d+\\$)?(@|lld|llu|d)")
        var pattern = "^"
        var last = key.startIndex
        for match in field.matches(in: key, range: NSRange(key.startIndex..., in: key)) {
            let range = Range(match.range, in: key)!
            pattern += NSRegularExpression.escapedPattern(for: String(key[last..<range.lowerBound])) + ".+?"
            last = range.upperBound
        }
        pattern += NSRegularExpression.escapedPattern(for: String(key[last...])) + "$"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    @Test("nenhum texto aprova nem tem travessao, e todos estao traduzidos nos doze idiomas")
    func noForbiddenWords() throws {
        let catalog = try Self.catalog()
        let languages = ["en", "es", "fr", "de", "hi", "zh-Hans", "ja", "ko", "tr", "id", "vi", "ar"]
        // Uma frase pode ser varias chaves juntas (a venda testada); cada pedaco e conferido.
        let texts = Set(Self.everyText().flatMap { text -> [String] in
            var parts: [String] = []
            var current = ""
            for character in text {
                current.append(character)
                if ".?".contains(character), catalog.keys.contains(where: { Self.matches($0, current.trimmingCharacters(in: .whitespaces)) }) {
                    parts.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                }
            }
            if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current.trimmingCharacters(in: .whitespaces)) }
            return parts
        })
        for text in texts {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "\(text)")
            for word in Self.forbidden["pt"]! { #expect(!Self.says(text, word, spaced: true), "pt \(word): \(text)") }
            // A chave mais especifica que casa (a de mais texto fixo).
            let keys = catalog.keys.filter { Self.matches($0, text) }
                .sorted { $0.replacingOccurrences(of: "%@", with: "").count > $1.replacingOccurrences(of: "%@", with: "").count }
                .prefix(1)
            #expect(!keys.isEmpty, "sem chave no catalogo: \(text)")
            for key in keys {
                for language in languages {
                    let value = catalog[key]?[language]
                    #expect(value?.isEmpty == false, "\(language) sem traducao: \(key)")
                    guard let value else { continue }
                    #expect(!value.contains("\u{2014}") && !value.contains("\u{2013}"), "\(language) travessao: \(key)")
                    for word in Self.forbidden[language]! {
                        #expect(!Self.says(value, word, spaced: Self.spaced.contains(language)), "\(language) \(word): \(value)")
                    }
                }
            }
        }
    }
}

extension ContractRisk.Verdict {
    var toneForTest: ContractReadingCard.Tone {
        switch self {
        case .high: return .high
        case .caution: return .caution
        case .info, .nothingFound: return .neutral
        }
    }
}
