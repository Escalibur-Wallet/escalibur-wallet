import XCTest

/// Receber BTC mostra tambem o WBTC, e Receber ETH o WETH e o ETH da Binance, como
/// "Outras formas", cada uma com o nome do proprio token (pedido do dono, 15/10/2026). Com `-sem-outra-chave`: as redes EVM
/// da carteira de teste herdam a recusa do contrato instalado (EIP-7702) na Ethereum da rede de verdade (`SecurityFlowHelpers`).
final class ReceiveOtherFormsTests: XCTestCase {
    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots = ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png"))
        }
    }

    func testWrappedFormsInsideTheCoin() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-sem-outra-chave"]
        app.launch()
        // O botao pelo identificador, e so depois de a carteira assentar: a lista de saldos
        // que chega mexe a tela, e um toque pelo texto caia numa linha de moeda.
        let receive = app.buttons["acao-receber"]
        XCTAssertTrue(receive.waitForExistence(timeout: 30))
        sleep(6)
        receive.tap()

        let btc = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'BTC,'")).firstMatch
        if !btc.waitForExistence(timeout: 20) { shot("receber-sem-btc", app); print("ROTULOS:", app.buttons.allElementsBoundByIndex.prefix(25).map { $0.label }) }
        XCTAssertTrue(btc.exists)
        btc.tap()
        XCTAssertTrue(app.buttons["outra-forma-WBTC-ethereum"].waitForExistence(timeout: 5))
        let bitcoin = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Bitcoin'")).firstMatch
        XCTAssertTrue(bitcoin.exists)
        let wbtc = app.buttons["outra-forma-WBTC-ethereum"]
        XCTAssertTrue(wbtc.exists)
        XCTAssertTrue(wbtc.label.contains("WBTC") || wbtc.staticTexts.matching(NSPredicate(format: "label CONTAINS 'WBTC'")).firstMatch.exists,
                      "a linha da Ethereum deveria dizer que e o WBTC")
        XCTAssertTrue(app.buttons["outra-forma-BTCB-bnb"].exists)
        shot("receber-btc-formas", app)
        // A forma abre o endereco da rede dela, com o nome do token.
        wbtc.tap()
        XCTAssertTrue(app.staticTexts["pela rede Ethereum"].waitForExistence(timeout: 10), "a WBTC deveria abrir no endereco da Ethereum")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'WBTC'")).firstMatch.exists, "a tela da Ethereum deveria dizer que e o WBTC")
        shot("receber-wbtc", app)
        // Embaixo do QR, todas as formas do BTC, a nativa inclusive (pedido do dono, 16/10/2026).
        let selector = app.buttons["receber-rede"]
        XCTAssertTrue(selector.waitForExistence(timeout: 5))
        selector.tap()
        let native = app.buttons["forma-BTC-bitcoin"]
        XCTAssertTrue(native.waitForExistence(timeout: 5), "o seletor deveria ter a rede Bitcoin")
        XCTAssertTrue(app.buttons["forma-WBTC-ethereum"].exists, "o seletor deveria ter o WBTC")
        XCTAssertTrue(app.buttons["forma-cbBTC-base"].exists)
        shot("receber-wbtc-seletor", app)
        native.tap()
        XCTAssertTrue(app.staticTexts["pela rede Bitcoin"].waitForExistence(timeout: 5))

        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        let eth = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'ETH,'")).firstMatch
        XCTAssertTrue(eth.waitForExistence(timeout: 10))
        eth.tap()
        XCTAssertTrue(app.buttons["outra-forma-ETH-bnb"].waitForExistence(timeout: 5))
        app.swipeUp()
        shot("receber-eth-formas", app)

        // XRP: a rede XRP Ledger como rede, e o XRP da Binance so em "Outras formas".
        app.navigationBars.buttons.firstMatch.tap()
        let xrp = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'XRP, XRP'")).firstMatch
        XCTAssertTrue(xrp.waitForExistence(timeout: 10))
        xrp.tap()
        // Na mesma lista de redes, a BNB Chain diz que e o XRP da Binance.
        let xrpBNB = app.buttons["outra-forma-XRP-bnb"]
        XCTAssertTrue(xrpBNB.waitForExistence(timeout: 5))
        XCTAssertTrue(xrpBNB.label.contains("XRP (Binance-Peg)") || xrpBNB.staticTexts.matching(NSPredicate(format: "label CONTAINS 'XRP (Binance-Peg)'")).firstMatch.exists,
                      "a linha da BNB Chain deveria dizer que e o XRP da Binance")
        shot("receber-xrp-formas", app)
        xrpBNB.tap()
        XCTAssertTrue(app.staticTexts["pela rede BNB Chain"].waitForExistence(timeout: 10), "o XRP da Binance deveria abrir no endereco da BNB Chain")
        XCTAssertTrue(app.staticTexts["XRP (Binance-Peg) · BEP-20"].exists, "a tela da BNB Chain deveria dizer que e o XRP da Binance")
        shot("receber-xrp-binance", app)

        // SOL: a Solana e a BNB Chain (BEP-20) na mesma lista.
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        let sol = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'SOL, Solana'")).firstMatch
        XCTAssertTrue(sol.waitForExistence(timeout: 10))
        sol.tap()
        XCTAssertTrue(app.buttons["outra-forma-SOL-bnb"].waitForExistence(timeout: 5))
        // E o SOL da Wormhole nas redes EVM.
        XCTAssertTrue(app.buttons["outra-forma-SOL-ethereum"].exists)
        XCTAssertTrue(app.buttons["outra-forma-SOL-arbitrum"].exists)
        shot("receber-sol-redes", app)
    }

    /// A SHIB na BNB Chain: o CoinGecko so lista a da Ethereum, o CoinPaprika tambem a da BNB.
    /// As redes das duas fontes aparecem juntas, fora da lista verificada (17/10/2026). Com uma rede so na lista, a SHIB abre
    /// direto no endereco da Ethereum, e as outras redes ficam no link embaixo dele (30/10/2026).
    /// As respostas do CoinGecko e do CoinPaprika vem gravadas (`-rede-gravada`, `RecordedNetwork` em DebugDemo.swift), e nao
    /// da cota publica deles, que acaba neste Mac: a mesma leitura, a mesma conferencia do nome e do simbolo no CoinPaprika e
    /// a mesma espera de 2 s pela rede, nos bytes gravados.
    func testNetworksFromBothSources() {
        let recorded = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/rede-gravada")
        for name in ["coingecko-moeda-shiba-inu.json", "coinpaprika-busca-shib.json", "coinpaprika-moeda-shib-shiba-inu.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: recorded.appendingPathComponent(name).path),
                          "falta a resposta gravada \(name) (RecordedNetwork, DebugDemo.swift)")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-sem-outra-chave", "-rede-gravada", recorded.path]
        app.launch()
        let receive = app.buttons["acao-receber"]
        XCTAssertTrue(receive.waitForExistence(timeout: 30))
        sleep(6)
        receive.tap()
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("SHIB")
        let shib = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'SHIB,'")).firstMatch
        XCTAssertTrue(shib.waitForExistence(timeout: 10))
        shib.tap()
        // O link so existe embaixo do endereco da Ethereum.
        XCTAssertTrue(app.staticTexts["pela rede Ethereum"].waitForExistence(timeout: 15), "a SHIB deveria abrir no endereco da Ethereum")
        let more = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'SHIB em outras redes'")).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30), "as redes da outra fonte nao apareceram")
        for _ in 0..<3 where !more.isHittable { app.swipeUp() }
        more.tap()
        // Uma rede nova so (a BNB): direto no endereco dela, com o contrato do CoinGecko ou do CoinPaprika; mais de uma, a lista.
        let bnbRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'BNB Chain'")).firstMatch
        let bnbScreen = app.staticTexts["pela rede BNB Chain"]
        let shown = Date().addingTimeInterval(30)
        while !bnbRow.exists && !bnbScreen.exists && Date() < shown { sleep(1) }
        XCTAssertTrue(bnbRow.exists || bnbScreen.exists, "a SHIB da BNB deveria aparecer")
        shot("receber-shib-redes", app)
    }

    /// A busca do que comprar na rede da venda (bug do dono, 10/12/2026), com a trava de 06/11/2026 inteira (revisao de
    /// privacidade de 10/12/2026): vendendo USDT na BNB Chain, com SHIB na Ethereum (`-saldo-shib`), "shib" mostra na secao
    /// desta rede a linha "Shiba Inu · BNB Chain", nao verificada, sem tocar em "Buscar ... em todas as moedas" e sem nada sair
    /// do aparelho: ela vem da lista de dentro do app, sem contrato escolhido (a lista tem a Binance-Peg e a da Wormhole na
    /// BNB Chain). O toque confere nas duas fontes (as respostas gravadas de `testNetworksFromBothSources`), e o CoinPaprika
    /// gravado aponta a Binance-Peg (0x2859...): o Adicionar moeda abre com ela.
    func testTradeSearchFindsCoinOnSellingChain() {
        let recorded = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/rede-gravada")
        let app = XCUIApplication()
        // `-rede-gravada-atraso 3`: cada resposta gravada chega 3 s depois, e o "Conferindo o contrato…" fica na tela sem
        // corrida (sem o atraso, a conferencia responde no mesmo quadro).
        app.launchArguments = ["-reset", "-demo", "-tela", "trocar-usdt-bnb", "-saldo-shib", "-rede-gravada", recorded.path,
                               "-rede-gravada-atraso", "3"]
        app.launch()
        let buy = app.buttons["escolher-token-Você recebe"]
        XCTAssertTrue(buy.waitForExistence(timeout: 30))
        sleep(4)
        buy.tap()
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("shib")
        // A SHIB da Ethereum combina com o texto: a busca de fora espera o toque, e a linha desta rede ja aparece sem ele.
        let here = app.buttons["troca-sugerida-SHIB"]
        XCTAssertTrue(here.waitForExistence(timeout: 15), "a SHIB da BNB Chain deveria aparecer sem tocar em Buscar")
        XCTAssertTrue(app.buttons["troca-buscar-todas"].exists, "com algo local, a busca de fora so sai com o toque")
        XCTAssertFalse(app.staticTexts["Mais moedas, fora da lista verificada"].exists, "nada da busca de fora sem o toque")
        XCTAssertTrue(here.label.contains("BNB Chain"), "a linha deveria dizer a rede: \(here.label)")
        XCTAssertTrue(here.label.contains("SHIB"))
        // A secao das outras redes continua, com a rede na linha, depois da linha desta rede.
        let elsewhere = app.staticTexts["Suas moedas em outras redes"]
        XCTAssertTrue(elsewhere.exists, "a SHIB da Ethereum deveria aparecer em Suas moedas em outras redes")
        XCTAssertLessThan(here.frame.minY, elsewhere.frame.minY)
        shot("troca-shib-na-bnb", app)
        // O toque confere o contrato nas duas fontes (com o atraso, o estado de espera fica pelo menos 3 s na linha), e so entao
        // abre o Adicionar moeda com a rede e o contrato.
        here.tap()
        let checking = app.buttons.matching(NSPredicate(format: "identifier == 'troca-sugerida-SHIB' AND label CONTAINS 'Conferindo o contrato'")).firstMatch
        XCTAssertTrue(checking.waitForExistence(timeout: 3), "o toque deveria mostrar \"Conferindo o contrato…\" na linha")
        let contract = app.textFields.matching(NSPredicate(format: "value CONTAINS[c] '0x2859'")).firstMatch
        XCTAssertTrue(contract.waitForExistence(timeout: 30)
                      || app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] '0x2859'")).firstMatch.exists,
                      "o Adicionar moeda deveria abrir com o contrato da SHIB na BNB Chain")
        shot("troca-shib-na-bnb-adicionar", app)
    }
}
