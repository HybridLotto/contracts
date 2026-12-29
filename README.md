# Hybrid Lotto — smart contracts

Source code of the smart contracts behind [Hybrid Lotto](https://hybridlotto.win), a lottery on Polygon PoS. The same source is published and verified on Polygonscan. This repository holds it together with its tests, so that anyone can read it, build it and check that the build matches the code on chain.

## How a round works

- Each round is its own contract, created by the factory. Every ticket is recorded in the round contract.
- When the round closes, its contract requests a random number from **Chainlink VRF v2.5**. The number arrives with a cryptographic proof that is checked on chain, so nobody, including us, can choose or change the winners.
- Three winners are drawn. The prize pool is split **65% / 25% / 10%**. The split is written into the round when it is created and cannot change for that round.
- Prizes are paid in USDC (native USDC on Polygon). A winner can also claim a prize directly from the round contract after a set delay. A cancelled round lets every buyer with a wallet take a refund on their own.

## What it is not

- Not a deposit or investment platform: there is no account to top up, no balance and nothing to withdraw. A ticket is for one round; a prize in USDC goes straight to the winner's own wallet.
- We never ask for a fee, a tax or any other payment to release a prize, and never for a recovery phrase or a private key.
- A ticket is a game of chance, not an investment: it brings no interest or income.

## Contracts

| File | What it is |
|---|---|
| `src/v3/LotteryFactoryV3.sol` | The factory. Deployed once; creates every round and keeps the registry of rounds. |
| `src/v3/LotteryRoundV3.sol` | One round: tickets, the VRF draw, prizes, refunds. |
| `src/v3/RoundDeployerV1.sol` | The blueprint that builds rounds for the factory. |
| `src/v3/RoundConfigV1.sol` | The settings of a round and the checks they must pass. |
| `src/v3/IRoundDeployer.sol` | The interface between the factory and a blueprint. |

Deployed addresses are listed in [DEPLOYED.md](DEPLOYED.md).

## Roles

- **Admin** — a 2-of-3 multisig (Safe). It can propose a new round blueprint, which becomes usable only 48 hours later, and it alone can lift a pause. A round, once created, never changes.
- **Operator** — creates, draws and cancels rounds, and can pause a round. It cannot choose the winners: they come only from Chainlink VRF. A pause stops the backend's actions, never a person's own claim or refund.
- **Backend** — records ticket sales and pays prizes. A winner who bought through Telegram or by card has no wallet in the round, so the backend sends the prize, in up to three parts, to the addresses it names. It cannot change the amount: the parts must add up to exactly the prize set by the draw. Every payout is an on-chain event that anyone can see.
- **A winner with a wallet** can take the prize directly from the round contract once the delay has passed. Nobody, the admin included, can close that path. A prize that nobody collects within the claim window (7 to 30 days, set for each round) goes to the round's forfeit recipient.

## Check a round yourself

1. Open *Round history* on [hybridlotto.win](https://hybridlotto.win/history) and pick a round — each round has its own contract address.
2. Open that address on [Polygonscan](https://polygonscan.com): you will see the tickets recorded in the round.
3. Find the request to Chainlink VRF and its answer — the random number that picked the winners.
4. Find the payouts: the USDC prizes sent to the winners' wallets.

More: [hybridlotto.win/trust](https://hybridlotto.win/trust).

## Build and test

Requires [Foundry](https://book.getfoundry.sh) (tested with 1.5.1). The dependencies are not copied here; fetch them at the exact versions the deployed build used:

```bash
git clone https://github.com/OpenZeppelin/openzeppelin-contracts lib/openzeppelin-contracts
git -C lib/openzeppelin-contracts checkout 0bd6f02adc5d88798a39b722c6caf78c58920d57

git clone --branch 1.3.0 --depth 1 https://github.com/smartcontractkit/chainlink-brownie-contracts lib/chainlink-brownie-contracts

git clone --branch v1.15.0 --depth 1 https://github.com/foundry-rs/forge-std lib/forge-std

forge build
forge test
```

The fork test (`test/v3/Fork.t.sol`) runs against Polygon mainnet only when `POLYGON_RPC_URL` is set; otherwise it is skipped.

### Compare the build with the code on chain

The compiler settings are pinned in `foundry.toml` (solc 0.8.24, `cancun`, optimizer 200 runs, fixed remappings), so the same sources give the same bytecode. Hash the factory built here and the code at the factory address on Polygon:

```bash
cast keccak $(forge inspect LotteryFactoryV3 deployedBytecode)
cast keccak $(cast code 0x20D2c608abb9256344F6E0Fd5ed7e1fF634f3AB4 --rpc-url https://polygon-bor-rpc.publicnode.com)
```

Both should print:

```
0x1a81f90ff3eff6fbdead90328d59f89fb5c40b58a12c180d5d71a8657ced82f5
```

## Security

Found a vulnerability? See [SECURITY.md](SECURITY.md).

## Links

- Website: <https://hybridlotto.win>
- How to verify us: <https://hybridlotto.win/trust>
- Questions and answers: <https://hybridlotto.win/faq>
- The factory on Polygonscan (name tag "Hybrid Lotto: Factory"): <https://polygonscan.com/address/0x20D2c608abb9256344F6E0Fd5ed7e1fF634f3AB4>
- Telegram bot: [@HybridLotteryBot](https://t.me/HybridLotteryBot)
- Telegram channel: [@HybridLotto](https://t.me/HybridLotto)
- X (Twitter): [@HybridLotto](https://x.com/HybridLotto)
- Support: support@hybridlotto.win

18+. A lottery is a game of chance. Online lotteries are restricted or prohibited in some countries — play only where it is legal for you.

## Copyright

© Hybrid Lotto Team. All rights reserved — source published for verification only. No license is granted to copy, modify or deploy this code.
