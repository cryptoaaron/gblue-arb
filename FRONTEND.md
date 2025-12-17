# Frontend Integration Guide

This project exposes two entrypoint contracts (`GBlueArbBNB` on BNB and `GBlueArbAbstract` on Abstract). Both share the same external surface:
- `initiateArb(uint256 usdcAmount, uint256 minGBlueOut, uint256 minUsdcOut, ExecutionMode mode)` (payable)
- `setPeer(uint32 eid, address peer)` (owner only)
- `setComposeOptions(bytes)` (owner only)
- Fee/withdraw/rescue admin methods

For users, the only required flow is:

## 1) Approve USDC
- BNB: USDC `0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d` (18 decimals)
- Abstract: USDC `0x84A71ccD554Cc1b02749b35d22F684CC8ec987e1` (6 decimals)

Approve the corresponding contract address for the exact `usdcAmount` you plan to use.

Example (ethers v5):
```ts
const usdc = new ethers.Contract(USDC_ADDRESS, erc20Abi, signer);
await usdc.approve(arbAddress, usdcAmount);
```

## 2) Call `initiateArb`
- Parameters:
  - `usdcAmount`: desired amount (chain-specific decimals).
  - `minGBlueOut`: slippage floor on the source swap (set a real value; `0` disables).
  - `minUsdcOut`: destination-chain USDC minimum; used only when `mode` is `ABORT_IF_UNPROFITABLE`.
  - `mode`: `0` = FORCE_EXECUTE (swap to USDC with no destination min), `1` = ABORT_IF_UNPROFITABLE (enforce `minUsdcOut`, fall back to gBLUE if unmet).
- Send sufficient native `msg.value` to cover LayerZero fees. Start with a buffer (e.g., `0.02` native) and adjust based on fee quotes/retries.

Example (ethers v5):
```ts
await arb.initiateArb(usdcAmount, minGBlueOut, minUsdcOut, 0, { value: ethers.utils.parseEther("0.02") });
```

## Results
- BNB origin: USDC → BLUE → gBLUE, bridged to Abstract, swapped to USDC, fee-on-profit, USDC paid to user on Abstract.
- Abstract origin: USDC → gBLUE, bridged to BNB, unstake gBLUE → BLUE → USDC, fee-on-profit, USDC paid to user on BNB.

## Frontend artifacts
- Run `pnpm hardhat run scripts/generateFrontendContracts.ts` after each deployment to emit `frontend/contracts.ts` with the latest addresses and ABIs for both chains.
