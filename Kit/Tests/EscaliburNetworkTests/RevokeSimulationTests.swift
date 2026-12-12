import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// A simulacao da remocao EIP-7702 antes do envio (`EVMReader.revokeAuthorizationApplies`): checagem de vivacidade
/// (revisao independente de 08/12/2026, M3).
@Suite("EVM: simulacao da remocao da delegacao")
struct RevokeSimulationTests {
    @Test("O gas da tupla valida pela especificacao: 46000 menos o reembolso com o teto de um quinto")
    func gasWhenApplied() {
        #expect(EVMReader.revokeGasWhenApplied == 36_800)
    }

    @Test("So o gas exato aceita; a chamada que falhou recusa; o no que ignora a lista e o delegado caro nao decidem")
    func verdicts() {
        #expect(EVMReader.revokeSimulationVerdict(status: "0x1", gasUsed: 36_800, chain: .ethereum) == true)
        // S1 (revisao final de 08/12/2026): a chamada que falhou (status 0) so recusa quando a simulacao mostra a tupla
        // processada (os 25000 cobrados: o gas alcanca os 46000 do intrinseco). O operador que ignora `authorizationList`
        // roda o contrato instalado, que reverte gastando pouco: nao prova nada, e a remocao valida nao e mais barrada.
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 21_900, chain: .ethereum) == nil)
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 36_800, chain: .ethereum) == nil)
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 45_999, chain: .ethereum) == nil)
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 46_000, chain: .ethereum) == false)
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 2_000_000, chain: .ethereum) == false)
        // Sem o gas na resposta, ou na Arbitrum (o gas leva a parcela da L1): a falha nao decide.
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: nil, chain: .ethereum) == nil)
        #expect(EVMReader.revokeSimulationVerdict(status: "0x0", gasUsed: 2_000_000, chain: .arbitrum) == nil)
        // O no que ignora `authorizationList` roda o delegado com dados vazios: 21000 e pouco, nao prova nada.
        #expect(EVMReader.revokeSimulationVerdict(status: "0x1", gasUsed: 21_350, chain: .ethereum) == nil)
        // O mesmo no com um delegado de fallback caro: acima de 46000, tambem nao recusa uma remocao valida.
        #expect(EVMReader.revokeSimulationVerdict(status: "0x1", gasUsed: 61_000, chain: .ethereum) == nil)
        // Arbitrum: o gas usado leva a parcela da L1.
        #expect(EVMReader.revokeSimulationVerdict(status: "0x1", gasUsed: 40_112, chain: .arbitrum) == nil)
        #expect(EVMReader.revokeSimulationVerdict(status: nil, gasUsed: 36_800, chain: .ethereum) == nil)
    }

    @Test("Algum contra recusa; algum a favor sem contra aceita; o resto nao decide")
    func combine() {
        #expect(EVMReader.combineRevokeVerdicts([true, false]) == false)
        #expect(EVMReader.combineRevokeVerdicts([true, nil]) == true)
        #expect(EVMReader.combineRevokeVerdicts([nil, nil]) == nil)
        #expect(EVMReader.combineRevokeVerdicts([]) == nil)
    }

    @Test("B8: 'sem contrato' e 'removido' so com TODOS os operadores da lista respondendo o mesmo; quem nao respondeu nao vira limpa")
    func wholeList() {
        let all: Set<String> = ["publicnode", "tenderly", "drpc"]
        let clean: [UInt8] = []
        let delegated: [UInt8] = [0xef, 0x01, 0x00] + [UInt8](repeating: 0x11, count: 20)
        #expect(EVMReader.wholeListAnswer([("publicnode", clean), ("tenderly", clean), ("drpc", clean)], operators: all) == clean)
        // Um operador no banco (ou fora do ar) nao respondeu: nada decide, e a tela diz "Não deu para conferir agora".
        #expect(EVMReader.wholeListAnswer([("publicnode", clean), ("tenderly", clean)], operators: all) == nil)
        // Um deles ve o contrato: nada decide.
        #expect(EVMReader.wholeListAnswer([("publicnode", clean), ("tenderly", clean), ("drpc", delegated)], operators: all) == nil)
        // Todos veem o mesmo contrato: e ele.
        #expect(EVMReader.wholeListAnswer([("publicnode", delegated), ("tenderly", delegated), ("drpc", delegated)], operators: all) == delegated)
        // Uma rede com um operador so nunca confirma; com dois, os dois.
        #expect(EVMReader.wholeListAnswer([("a", clean)], operators: ["a"]) == nil)
        #expect(EVMReader.wholeListAnswer([("a", clean), ("b", clean)], operators: ["a", "b"]) == clean)
        #expect(EVMReader.wholeListAnswer([(String, [UInt8])](), operators: all) == nil)
    }

    @Test("B1 das autorizacoes: so a chamada que reverteu vira 'sem autorizacao'; limite de consultas e erro do provedor sobem")
    func revertedOnly() {
        #expect(TradeStateReader.executionReverted(JSONRPC.RPCError(code: 3, message: "execution reverted")))
        #expect(TradeStateReader.executionReverted(JSONRPC.RPCError(code: -32000, message: "Execution Reverted: no allowance")))
        #expect(!TradeStateReader.executionReverted(JSONRPC.RPCError(code: -32005, message: "limit exceeded")))
        #expect(!TradeStateReader.executionReverted(JSONRPC.RPCError(code: -32603, message: "internal error")))
        #expect(!TradeStateReader.executionReverted(JSONRPC.RPCError(code: 429, message: "Too Many Requests")))
    }
}
