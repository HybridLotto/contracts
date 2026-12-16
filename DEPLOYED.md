# Deployed contracts — Polygon PoS (chain id 137)

| Contract | Address |
|---|---|
| Factory (`LotteryFactoryV3`) | [`0x20D2c608abb9256344F6E0Fd5ed7e1fF634f3AB4`](https://polygonscan.com/address/0x20D2c608abb9256344F6E0Fd5ed7e1fF634f3AB4) |
| Round blueprint No. 1 (`RoundDeployerV1`) | [`0xe3930E3f4FE76bE6114Fb7198c78c9C38410f1E4`](https://polygonscan.com/address/0xe3930E3f4FE76bE6114Fb7198c78c9C38410f1E4) |
| Settings validator | [`0x845F8493e880D25F2344E4bDBd76036A36FEFe56`](https://polygonscan.com/address/0x845F8493e880D25F2344E4bDBd76036A36FEFe56) |

Each round is a separate `LotteryRoundV3` contract created by the factory. The addresses of past and current rounds are on [hybridlotto.win/history](https://hybridlotto.win/history) and in the factory's registry.

External contracts the rounds use:

| Contract | Address |
|---|---|
| USDC (native, Circle) | [`0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359`](https://polygonscan.com/address/0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359) |
| Chainlink VRF v2.5 coordinator | [`0xec0Ed46f36576541C75739E915ADbCb3DE24bD77`](https://polygonscan.com/address/0xec0Ed46f36576541C75739E915ADbCb3DE24bD77) |
