@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A1 (08/12/2026): o bloco que a leitura agrupada da troca compara com o piso da prova de inclusao tem de ser o do
/// `eth_blockNumber` da rede. Na Arbitrum One, `block.number` dentro de um contrato e o bloco da L1, e o `getBlockNumber()`
/// do Multicall3 nao serve: la a subchamada e o `arbBlockNumber()` do ArbSys (`Multicall3.blockNumberCall`).
///
/// Este teste refaz a conferencia em toda rede de `Multicall3.deployedChainIDs`: pergunta o `eth_blockNumber` a uma fonte e,
/// NAQUELE bloco, a subchamada pelo `aggregate3`. Os dois numeros tem de ser iguais. Rede nova na lista passa por aqui antes.
/// So com ESCALIBUR_REDE=1; so leitura, sem endereco de ninguem.
@Suite("Multicall3 ao vivo: o bloco da subchamada e o do eth_blockNumber", .enabled(if: Live.enabled), .serialized)
struct Multicall3BlockLiveTests {
    static func block(_ reader: TradeStateReader, _ provider: ProviderPool.Provider, chain: Chain, call: Multicall3.Call, at tag: String) async throws -> BigUInt {
        let text = try await reader.rpc(provider, chain: chain, "eth_call", [
            .object(["to": TradeStateReader.address(Multicall3.address), "data": TradeStateReader.data(try Multicall3.aggregate3([call]))]),
            .string(tag),
        ], as: String.self)
        let bytes = try #require(Hex.decode(String(text.dropFirst(2))))
        let word = try #require(try Multicall3.decodeAggregate3(bytes, expected: 1)[0])
        #expect(word.count == 32)
        return BigUInt(bigEndian: word)
    }

    @Test("Em cada rede da lista, a subchamada do bloco devolve o numero do eth_blockNumber; na Arbitrum, o getBlockNumber nao")
    func blockNumberMatchesTheChainHead() async throws {
        let reader = TradeStateReader()
        for chain in Chain.all where Multicall3.isDeployed(on: chain) {
            var checked = 0
            for provider in await reader.readProviders(chain) where checked < 2 {
                // A fonte que nao responde, ou que ainda nao tem o bloco que ela mesma anunciou, passa a vez.
                guard let tag = try? await reader.rpc(provider, chain: chain, "eth_blockNumber", [], as: String.self), let head = BigUInt(hex: tag),
                      let read = try? await Self.block(reader, provider, chain: chain, call: Multicall3.blockNumberCall(on: chain), at: tag)
                else { continue }
                #expect(read == head, "\(chain.id) \(provider.name): subchamada \(read.decimalString), eth_blockNumber \(head.decimalString)")
                if chain.evmChainID == 42161 {
                    let plain = Multicall3.Call(target: Multicall3.address, data: Multicall3.getBlockNumberFunction.selector)
                    let l1 = try await Self.block(reader, provider, chain: chain, call: plain, at: tag)
                    #expect(l1 * 10 < head, "arbitrum: o getBlockNumber devolveu \(l1.decimalString), e o esperado era o bloco da L1")
                }
                checked += 1
            }
            #expect(checked >= 1, "\(chain.id): nenhuma fonte respondeu")
        }
    }
}
