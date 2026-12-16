# Gringotts Wizarding Bank · Local lending market

This is an experimental isolated market for a native TAO balance and a six-decimal mock USDC token. All three deployed contracts require chain ID 31337. The included launcher creates its own unforked Anvil process on loopback. It uses disposable unlocked accounts and never loads a wallet, key file, external RPC URL or real token address.

## Run and verify

Use Foundry with Forge, Cast and Anvil, plus Python 3.10 or later. This build was exercised with Foundry 1.8.4, Solidity 0.8.30 and the Cancun EVM target. Forge can download the pinned compiler on the first build. Solidity library sources are included.

From the `contracts` directory, run the following commands.

```sh
forge build
forge test -vv
python3 bin/export_abi.py --check
python3 bin/demo.py
```

The Python smoke test deploys the market, approves mock tokens, supplies 100,000 mUSDC, deposits 1,000 simulated TAO and borrows 60,000 mUSDC. It moves the mock TAO quote from $150 to $90, settles 10,000 mUSDC for 120 TAO, repays the remaining debt and closes all positions. It checks transaction receipts and final balances before shutting down the local node.

For a session that stays open after the initial loan, use the following command.

```sh
python3 bin/demo.py --serve --port 8545
```

The launcher writes `local-deployment.json` with the addresses and local RPC endpoint. Account 0 is the guardian, 1–3 are price publishers, 4 supplied the funds, 5 took the loan, 6 can liquidate and 7 is available for experimenting with the [local SDK](../sdk/). Ctrl+C stops the process and removes the manifest. The test accounts are public by design. Keep the node bound to loopback. Quotes expire after an hour of chain time. Restart the session for a fresh fixture.

The read-only interface files in `abi/` are JSON arrays. Run `python3 bin/export_abi.py` after an interface change to regenerate them.

## Contract behavior

| Component | Behavior |
| --- | --- |
| `LendingPool.sol` | Tracks collateral, spendable cash, nontransferable lender shares, debt shares, interest, reserves and losses. No miner, validator or external risk-service calls occur in loan settlement. |
| `PriceOracle.sol` | Accepts direct reports from three distinct immutable addresses. At least two fresh reports must agree within 5% on both prices. |
| `InterestRateModel.sol` | Uses a utilization curve with a 2% starting APR, 10% at 80% utilization and 50% at full utilization. At 90% utilization the modeled borrower and lender rates are 30% and 22.95%. |
| `MockUSDC.sol` | Open local faucet with six decimals. Any test account can mint tokens. |

### Units and limits

- Each simulated native TAO is 10¹⁸ EVM units. Deposits and withdrawals must be exact multiples of 10⁹ EVM units, representing whole rao. A deposit requires `msg.value == amount`.
- One mUSDC is 10⁶ atomic units. The immutable asset must expose six decimals. The contract checks the exact amount received. The intended asset is the bundled mock with standard ERC-20 transfers.
- Both USD price inputs use six decimals. The collateral value in atomic mUSDC is the floor of `wei × taoUsd / (usdcUsd × 10¹²)`. Liquidation rounds native rewards down to whole rao.
- A borrow or a collateral withdrawal with remaining debt must leave LTV at or below 80%. A position becomes liquidatable strictly below a health factor of 1. Health is the collateral value multiplied by 85% and divided by debt, scaled by 10¹⁸. Zero debt returns the maximum uint256.
- The supply and debt origination caps are 20 million and 10 million mUSDC. Interest can accrue above the caps. The immutable guardian can pause new deposits of mUSDC and new loans. Repayment, collateral deposits, eligible withdrawals and liquidation stay available under the ordinary checks.
- Pass the maximum uint256 to `repay` to cover all accrued debt, provided the balance and allowance cover it. Liquidators can pay up to the smaller of the debt or the recoverable collateral value after the 8% bonus. Exhausted collateral triggers a write-off. Reserves absorb losses first and remaining losses reduce lender claims. A completely wiped pool with outstanding shares rejects new supply.

### Accounting and failure cases

The model applies simple interest at the rate set by the last accounting interval and compounds on each accrual. Read functions include pending interest. Remainders carry forward so frequent accrual does not continually erase fractional interest. The reserve receives 15% of interest. Borrow and supply rates are displayed in whole basis points.

Supply shares round down on mint and up on withdrawal. Debt shares round up on origination and down on partial repayment. Individual balances may differ from the pro-rata amount by less than one micro-USDC. A final repayment rounds the borrower's payment up, credits any whole micro-unit rounding surplus to reserves and burns their shares. Direct donations cannot move the share price. Lenders can withdraw only their own claims and only up to spendable cash. Reserved funds are excluded from spendable cash. The central accounting identity is

```text
accounted cash + total debt = total supplier assets + reserves
```

The oracle uses the component medians when the three publishers form at least two agreeing pairs. With only one agreeing pair it uses the lower collateral quote and higher debt quote of that pair. Both quotes must have been published within 3,600 seconds. Missing quorum blocks price-dependent actions including liquidation. A USDC price outside $0.98–$1.02 blocks new loans and withdrawals with outstanding debt. Repayment and debt-free collateral recovery bypass the oracle. Liquidation uses the quoted USDC price even during a depeg.

## Test coverage and boundaries

Foundry runs deterministic market scenarios, two 512-case fuzz tests and a 128 × 64 stateful accounting campaign. The handler interleaves four users, time changes, repricing, deposits, exits, loans, repayments and liquidations. Assertions cover total claims, cash, reserves, native balances, token conservation, rounding bounds and ownership. Tests also cover stale reports, disagreement, the exact liquidation boundary, depegs, pause behavior, bad debt, callback rejection and reentrancy.

This build is unaudited. The example publishers share a local node and provide synthetic observations. Publication time alone cannot establish that source data is recent or independent. The demo has no bridge, external feeds, live liquidator network, reserve funding commitment, governance timelock or production key management. No public network deployment or economic safety claim is implied. A production design would require independent sources with source timestamps, verified asset and chain semantics, executable liquidation-depth measurements, an independently reviewed recovery plan, and security and legal review.

## Included third-party sources

The minimal Solidity dependencies are vendored for reproducibility. OpenZeppelin sources were checked against the `@openzeppelin/contracts` 5.6.1 package. The invariant helper is from Forge Standard Library v1.11.0. Their license notices are in [lib/openzeppelin/LICENSE](lib/openzeppelin/LICENSE) and [lib/forge-std/LICENSE-MIT](lib/forge-std/LICENSE-MIT).

## Related repositories

- [Gringotts_miner](https://github.com/BlackCubeLabs/Gringotts_miner) — public forecast miner
- [Gringotts_validator](https://github.com/BlackCubeLabs/Gringotts_validator) — public scoring service
- Private desk: borrow stops at 80% LTV; health uses an 85% liquidation threshold

