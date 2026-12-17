@testable import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Cartao depois da troca que falha e ordem que sai (08/12/2026): retirar com approve(0) ou reduzir ao que as ordens usam.
@Suite("Autorizacoes: retirar e reduzir")
struct TradeAllowanceTests {
    typealias F = EVMTradeFixtures
    typealias H = EVMTradeHarness

    static let usdc = Asset(chainID: Chain.base.id, kind: .token(contract: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC",
                            name: "USD Coin", decimals: 6, coingeckoID: "usd-coin", isStablecoin: true)

    func engine(_ state: FakeTradeChain) throws -> EVMTradeEngine {
        H.engine(state: state, sources: try H.sources(EVMCallCounter()), transport: try H.baseTransport())
    }

    @Test("Os contratos conhecidos incluem os livros e o Permit2; o valor da autorizacao em texto, inclusive a ilimitada")
    func knownSpendersAndAmountText() {
        let spenders = TradeAllowanceSpenders.known(on: .base)
        #expect(spenders.contains { $0.address == CoWProtocol.vaultRelayer } && spenders.contains { $0.address == EIP712ValidatedMessage.permit2 })
        #expect(TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: 5_000_000).amountText.hasPrefix("5"))
        let unlimited = TradeAllowance(asset: Self.usdc, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: .uint256Max)
        #expect(unlimited.amountText == "ilimitada")
    }
    // Auditoria 4 de 17/12/2026, INFO c: os testes da retirada e da reducao (`planRevoke`, `limitAllowanceShort`) sairam com o
    // codigo: os apps nao tem mais tela que reduz ou retira a autorizacao (decisao do dono, 17/12/2026).
}
