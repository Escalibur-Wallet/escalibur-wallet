@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// As redes EVM que o aparelho conhece: nelas a troca sai pela fria; nas outras redes EVM do app, a mensagem clara antes do
/// toque.
@Suite("Carteira fria: redes EVM do aparelho")
struct ColdEVMNetworksTests {
    @Test("O aparelho conhece Ethereum, Optimism, BNB, Polygon, Base, Plasma, Arbitrum, Avalanche, Linea, Unichain e Sonic; X Layer nao")
    func redes() {
        for chain in [Chain.ethereum, .optimism, .bnb, .polygon, .base, .plasma, .arbitrum, .avalanche, .linea, .unichain, .sonic] {
            #expect(ColdOrderBuilder.deviceKnows(chain), "\(chain.id)")
        }
        #expect(!ColdOrderBuilder.deviceKnows(.xlayer))
        // As outras familias nao passam por esta lista.
        for chain in [Chain.xrpl, .stellar, .bitcoin, .tron] { #expect(ColdOrderBuilder.deviceKnows(chain), "\(chain.id)") }
    }

    @Test("Calldata EVM: 6.144 B na assinatura generica, 8.192 B na troca; no lote, o pedido v1 inteiro cabe em 8.192 B")
    func tetoDaCalldata() throws {
        let grande = try ColdEIP712OrderTests.tx([UInt8](repeating: 0xAB, count: 8_000))
        let display = ColdOrderDisplay(amount: 0, assetID: "ethereum", destination: grande.to.checksummed, fee: grande.maxExecutionCost)
        #expect(throws: ColdOrderError.tooLarge(bytes: 8_000)) { try ColdEVMOrder.build(grande, display: display) }
        #expect(try ColdEVMOrder.build(grande, display: display, maximumData: ColdEVMOrder.maximumData).answers.count == 7)
        let demais = try ColdEIP712OrderTests.tx([UInt8](repeating: 0xAB, count: 8_193))
        #expect(throws: ColdOrderError.self) {
            try ColdEVMOrder.build(demais, display: display, maximumData: ColdEVMOrder.maximumData)
        }
        // A maior calldata cujo pedido v1 cabe no registro 11 do lote.
        var low = 0, high = ColdEVMOrder.maximumData
        while low < high {
            let middle = (low + high + 1) / 2
            if ColdBatch.fitsInRecord(try ColdEIP712OrderTests.tx([UInt8](repeating: 0xAB, count: middle))) { low = middle } else { high = middle - 1 }
        }
        #expect(low > 7_900 && low < ColdBatch.maximumRecord, "teto de calldata no lote: \(low) B")
    }

    @Test("Lote: a autorizacao a uma ponte e o deposito dela (CCTP, Across, Legacy Mesh) entram; outro contrato com o mesmo seletor nao")
    func ponteNoLote() throws {
        let messenger = BridgeAllowlist.tokenMessenger
        let spoke = try #require(BridgeAllowlist.chain(.ethereum)?.across?.spokePool)
        let oft = try #require(USDT0Mesh.source(.ethereum)?.oft)
        for spender in [messenger, spoke, oft] {
            #expect(ColdBatch.batchable(try ColdEIP712OrderTests.tx(ERC20.approve(spender: spender, amount: 5_000_000)), chain: .ethereum))
        }
        let corpo = [UInt8](repeating: 0, count: 320)
        #expect(ColdBatch.batchable(try ColdEIP712OrderTests.tx(CCTPCalldata.depositForBurnWithHook.selector + corpo, to: messenger.checksummed), chain: .ethereum))
        #expect(ColdBatch.batchable(try ColdEIP712OrderTests.tx(AcrossCalldata.deposit.selector + corpo, to: spoke.checksummed), chain: .ethereum))
        #expect(ColdBatch.batchable(try ColdEIP712OrderTests.tx(USDT0Mesh.sendFunction.selector + corpo, to: oft.checksummed), chain: .ethereum))
        // O seletor do CCTP mandado ao SpokePool: nao e deposito de ponte.
        #expect(!ColdBatch.batchable(try ColdEIP712OrderTests.tx(CCTPCalldata.depositForBurnWithHook.selector + corpo, to: spoke.checksummed), chain: .ethereum))
    }
}
