# Privacy policy

This is a translation of the Portuguese policy. If the two differ, the Portuguese version prevails.

Escalibur Wallet is a wallet that runs entirely on your iPhone. There is no Escalibur account, sign-up or server, and the app only asks for your email if you open a ticket in Support, for the reply. This text says what the app keeps, where it keeps it, and who it talks to.

Escalibur Wallet is offered by X TECH A.I FUND HOLDING E PARTICIPACOES LTDA, CNPJ 64.019.520/0001-29, called Escalibur here. Contact: support@escaliburwallet.com.

## What stays on your iPhone

- **The wallet keys.** They stay in the iOS keychain, tied to this device, encrypted by Secure Enclave keys and by your PIN. They are not included in the iCloud backup and do not move to another iPhone.
- **Wallet names, addresses, contacts and settings.** They stay in an encrypted file in the app, outside the backup.
- **Price alerts.** The coins you marked, the rules and the last price seen stay in a separate file, outside the backup. It opens after the first unlock of the iPhone, and not only while the screen is unlocked like the rest: that is what lets the alert arrive with the screen locked. It holds no balance, address or wallet.
- **The widget.** The last coin you viewed or received and its price stay in a separate file, readable after the first unlock, so the widget can show it with the iPhone locked. It holds no balance, address or wallet.
- **Nothing leaves the device because of the app.** The recovery phrase (the words) only leaves when you yourself seal an Escalibur envelope, encrypted with a password of its own.

## What Escalibur receives

Nothing through the app, with one exception: the lookup log that Alchemy keeps in Escalibur's account, described below. The app has no usage analytics, crash reporting, ads or tracking, and talks to no Escalibur server. The code is published for audit, and an automatic check rejects any library of that kind.

## Who the app talks to

To show balances, prices and history, and to send and swap, the app talks directly to public services of each network, run by different companies. Each one sees your iPhone's IP and the addresses, amounts and transactions the app looks up or sends, and may notice that those addresses belong to the same person. A VPN hides the IP. Turning off a network you don't use in Settings stops its lookups.

With price alerts on (they come on with Bitcoin, Ethereum, XRP and Solana if you allow notifications, and turn off in Settings, Price alerts), the iPhone checks from time to time, also with the app closed, the price of the marked coins on CoinGecko and CoinPaprika. Both see the IP and the list of those coins, nothing else. For the widget, the iPhone also asks CoinGecko from time to time, with the app closed, for the price of the last coin you viewed or received.

Incoming alerts come off on a new install. If you turn them on, in Settings, Incoming alerts, the iPhone checks from time to time, also with the app closed, the balance of your accounts on the same services of each network the app already uses, from whatever IP the iPhone is on. On networks like Bitcoin, only the next receiving address and the last two used ones are checked, each address always with the same service. On every network, when a balance changes, a service from another company checks before the alert; if an address's service is down, that address waits for the next time. For that, the public addresses of those accounts and the last balance seen for each coin stay in a separate file on the iPhone, readable after the first unlock, outside the wallet's encrypted data. Passphrase wallets and watch-only wallets are left out. No key goes into it, and turning the alert off deletes the file.

With a limit order open, the iPhone asks CoW from time to time, also with the app closed, whether it was filled, to let you know. For that, the identifier of each open order (which carries the account address and the deadline, the same data CoW publishes) stays in a separate file, readable after the first unlock. The order leaves the file when it ends.

So the Receive and Market searches can find any coin, the text you type goes to CoinGecko (or to CoinPaprika, when CoinGecko does not answer), and when you tap a coin, the app asks which networks it exists on. Both see the IP and what was searched, with no address or balance. Text with three or more words from the wallet word lists never leaves the iPhone.

Viewing a transaction or an address on the network's explorer opens the iPhone's browser, outside the app, with the address or the hash in the page: the explorer's site sees it, and the browser history keeps it.

Inside the app, the list below is complete: the app cannot talk to any other address, and the code checks this in every version.

- **Coin prices, charts and logos:** `api.coingecko.com`, `api.coinpaprika.com`, `assets.coingecko.com`, `coin-images.coingecko.com`, `api.kraken.com`, `www.okx.com`. For the price of a token outside the list that the wallet holds, CoinGecko receives that token's contract or, if it was already recognized, the coin's identifier, at most every 15 minutes.
- **Charts for tokens CoinGecko does not list:** `api.geckoterminal.com`. It receives only the token contract and the network, never your address. The price from there draws the chart and does not count in the total balance.
- **Token list for Plasma, X Layer and Sonic, and for BNB Chain when Alchemy does not respond:** `tokens.coingecko.com`. The same list for everyone, downloaded without your address, so the app can find tokens on these networks; the balance of each one is read from the network's own services. Plasma, X Layer and Sonic have no history service: the app asks no one for their history, and Activity says so.
- **Logos of unlisted tokens:** `raw.githubusercontent.com`, only Trust Wallet's public logo repository. GitHub sees the IP and the contract of each token whose logo the app fetches. Only the logos of coins on the list and in the Market, the same for everyone, stay on the iPhone.
- **Bitcoin, Litecoin and Dogecoin:** `api.bitcore.io`, `api.blockchair.com`, `api.blockcypher.com`, `blockstream.info`, `litecoin.atomicwallet.io`, `litecoinspace.org`, `mempool.emzy.de`, `mempool.space`, `sochain.com`
- **Ethereum, Base, Arbitrum, Optimism, Polygon, BNB Chain, Avalanche, Plasma, X Layer, Linea, Unichain, Sonic and Celo:** `196.rpc.thirdweb.com`, `42220.rpc.thirdweb.com`, `9745.rpc.thirdweb.com`, `api-explorer.linea.build`, `api.avax.network`, `api.routescan.io`, `arb1.arbitrum.io`, `arbitrum-one-rpc.publicnode.com`, `arbitrum.blockscout.com`, `arbitrum.drpc.org`, `avalanche-c-chain-rpc.publicnode.com`, `avalanche.drpc.org`, `base-rpc.publicnode.com`, `base.blockscout.com`, `base.drpc.org`, `bsc-dataseed.bnbchain.org`, `bsc-dataseed1.defibit.io`, `bsc-dataseed1.ninicoin.io`, `bsc-rpc.publicnode.com`, `celo-rpc.publicnode.com`, `celo.blockscout.com`, `eth.blockscout.com`, `eth.drpc.org`, `ethereum-rpc.publicnode.com`, `explorer.optimism.io`, `forno.celo.org`, `linea-rpc.publicnode.com`, `linea.drpc.org`, `mainnet.base.org`, `mainnet.gateway.tenderly.co`, `mainnet.optimism.io`, `mainnet.unichain.org`, `optimism-rpc.publicnode.com`, `optimism.drpc.org`, `optimism.gateway.tenderly.co`, `plasma.gateway.tenderly.co`, `polygon-bor-rpc.publicnode.com`, `polygon.blockscout.com`, `polygon.drpc.org`, `polygon.gateway.tenderly.co`, `rpc-bsc.48.club`, `rpc.linea.build`, `rpc.plasma.to`, `rpc.soniclabs.com`, `rpc.xlayer.tech`, `sonic-rpc.publicnode.com`, `sonic.drpc.org`, `unichain-rpc.publicnode.com`, `unichain.blockscout.com`, `unichain.drpc.org`, `xlayer.drpc.org`
- **Base, Arbitrum, Polygon and BNB Chain history and tokens, and Linea history when its public explorer does not answer:** they come from Alchemy (`base-mainnet.g.alchemy.com`, `arb-mainnet.g.alchemy.com`, `polygon-mainnet.g.alchemy.com`, `bnb-mainnet.g.alchemy.com`, `linea-mainnet.g.alchemy.com`), with a free Escalibur key. The key identifies the app, not you. Alchemy sees the IP and the address looked up, like the other services of each network. It also keeps, for up to 10 days, a log of each lookup made with Escalibur's key, with the address looked up and the response (transactions and balances), and whoever signs in to Escalibur's Alchemy account can see that log.
- **Protected sends, swap and order simulation and receipts on Ethereum:** `rpc.flashbots.net`, `rpc.mevblocker.io`. When you tap Review on a swap or order on Ethereum, cancel an order or remove a token approval, MEV Blocker also receives your address and the assembled operation, to simulate it before you sign. After a transaction of yours on Ethereum goes out, it also reads its receipt and the transaction, to tell when it confirmed. When checking whether a token on Ethereum can be sold, it also receives the token contract, without your address.
- **Solana:** `api.mainnet.solana.com`, `public.rpc.solanavibestation.com`, `solana-mainnet.gateway.tatum.io`, `solana-rpc.publicnode.com`
- **XRP Ledger:** `rpc.ankr.com`, `s1.ripple.com`, `s2.ripple.com`, `xrplcluster.com`
- **Stellar:** `horizon.stellar.lobstr.co`, `horizon.stellar.org`
- **Tron:** `api.trongrid.io`, `api.tronstack.io`, `tron-rpc.publicnode.com`
- **TON:** `tonapi.io`, `toncenter.com`
- **Sui:** `fullnode.mainnet.sui.io`, `graphql.mainnet.sui.io`, `rpc-mainnet.suiscan.xyz`, `sui-mainnet.nodeinfra.com`
- **Cardano:** `api.koios.rest`, `api.yoroiwallet.com`, `zero.yoroiwallet.com`
- **Polkadot:** `polkadot-asset-hub-rpc.polkadot.io`, `rpc-asset-hub-polkadot.luckyfriday.io`, `asset-hub-polkadot-rpc.n.dwellir.com`, `statemint.api.onfinality.io`, `polkadot-asset-hub-public-sidecar.parity-chains.parity.io`, `subquery-history-polkadot-ah-prod.novasama-tech.org`
- **NEAR:** `api.fastnear.com`, `free.rpc.fastnear.com`, `near.drpc.org`, `rpc.shitzuapes.xyz`, `rpc.intea.rs`, `tx.main.fastnear.com`
- **Aptos:** `aptos-rest.publicnode.com`, `rpc.sentio.xyz`, `api.mainnet.aptoslabs.com`
- **Swaps and limit orders:** `aggregator-api.kyberswap.com`, `api.1inch.com`, `api.cow.fi`, `api.jup.ag`, `api.velora.xyz`, `li.quest`, `open-api.de1.exchange`. On networks like Ethereum, while you get quotes, each round goes with a randomly drawn address, never yours; your address only goes to the services that build the swap when you tap Review: the chosen one and, if the swap is split between services or the simulation refuses the chosen one, the others in that swap. CoW also receives your address to check for an open order, at most every 5 minutes. The 1inch receives your address and the order only when you place a limit order there and, after that, your address to list your open orders on that network, at most every 5 minutes. Swaps made through KyberSwap and LI.FI carry the name "escalibur" recorded in the transaction, on the network. CoW orders carry the name "Escalibur" in the document CoW publishes with the order, and the fingerprint of that document goes to the network when the order executes. It is public: anyone looking can see that the address used Escalibur.
- **Bridge between networks:** `iris-api.circle.com` (Circle) and `app.across.to` (Across). The quote goes without your address: only networks, coin and amount. To follow a bridge, the app sends the hash of the deposit transaction, which is public on the network.
- **Checking app updates:** `itunes.apple.com` (the App Store says which version of the app is the newest; only the app identifier and the store country go) and `escalibur-wallet.github.io` (Escalibur's site, where the version list signed by Escalibur comes from). Neither receives an address, a balance or a wallet.

Every request the app makes to these services carries the name "EscaliburWallet" as the program identifier, without the app version or the system version: each service knows the request came from Escalibur.

Each of these services has its own privacy policy.

## iPhone permissions

- **Face ID:** iOS decides. The app only receives "confirmed" or "not confirmed", never your face.
- **Camera:** only to read an address QR code, on the device. No image is saved.
- **Notifications:** all local, created on the iPhone itself, and only with your permission: the app has no push token and no server sends it anything. They go out for: price alerts (on by default for BTC, ETH, XRP and SOL), with the coin and the price, or only "Price alert", as you choose; incoming alerts (if you turn them on), only with "Coins arrived in your wallet", or with the amount and coin received, if you choose; a bridge arriving, without the amount; and limit orders, 24 hours before they expire, when they fill and when the deadline ends, without coin or amount. Never the wallet balance.
- **Microphone and speech recognition:** only if you turn on voice confirmation. Recognition runs on the device, with no Apple server; the audio is not recorded and what was said is not stored, only an encrypted fingerprint of the phrase.

## Clipboard

A copied address stays only on this device and expires by itself after 2 minutes. The wallet words can only be copied after a warning; the copy stays only on this device, never reaches your Mac and disappears after 1 minute.

## Your rights

Through the app, Escalibur receives and keeps no data of yours. The exception is the lookup log that Alchemy keeps in Escalibur's account, described above: Escalibur can only see it for up to 10 days. Alchemy itself keeps the IP of the lookups for up to 90 days, and other data about them under its own policy. Other than that, there is nothing on our side to access, correct or delete. Deleting the app deletes its files on this iPhone. The encrypted keys that iOS keeps in the keychain stay on the device after removal and are deleted on the first launch if the app is installed again. To delete a wallet right away, use Settings, the wallet, Remove from this iPhone.

## Contact

Questions about this policy or about your data: support@escaliburwallet.com. A support ticket leaves the app as an email, with the address you type for the reply, the topic, what you write, the app version and the iOS version, and is used only to reply. The app does not keep the ticket or your email. Never send the wallet words, the PIN or an envelope password.

## Changes

Changes to this policy come with a new version of the app and are recorded in the published code.
