# Security Audit: GBlueArb Contracts

**Date**: December 2024
**Contracts**: `GBlueArbAbstract.sol`, `GBlueArbBNB.sol`
**Auditor**: Internal Review

---

## Executive Summary

The GBlueArb contracts implement cross-chain arbitrage between Abstract and BNB chains using LayerZero's OFT bridge with compose messaging. The core architecture is sound, but several issues require attention before production deployment.

| Severity | Count |
|----------|-------|
| Critical | 1 |
| High | 2 |
| Medium | 4 |
| Low | 2 |

---

## Critical Issues

### C-1: Zero Slippage Protection on Destination Swaps

**Location**:
- `GBlueArbAbstract.sol:223-229` (`_processInboundGBlue`)
- `GBlueArbBNB.sol:223-229` (`_processInboundGBlue`)

**Description**:
Both contracts execute swaps with `amountOutMin: 0` when processing inbound gBLUE in the compose handler:

```solidity
uint256[] memory amounts = IAboreanRouter(ROUTER).swapExactTokensForTokens(
    _gBlueAmount,
    0, // <-- VULNERABLE: No slippage protection
    routes,
    address(this),
    block.timestamp + 15 minutes
);
```

**Impact**:
MEV bots can sandwich attack every compose execution:
1. Observe pending compose transaction in mempool
2. Front-run with large swap to move price unfavorably
3. Let compose execute at manipulated price
4. Back-run to capture profit

Users could lose significant value (10-50%+ in extreme cases).

**Remediation**:

Option A: Calculate minimum output at initiation and include in `ArbMessage`:

```solidity
struct ArbMessage {
    address user;
    uint256 usdcIn;
    uint256 gBlueAmount;
    uint256 pricePaid;
    uint256 minUsdcOut;      // <-- Add this field
    ExecutionMode mode;
    uint32 sourceChainId;
}
```

At initiation, calculate expected output with acceptable slippage:
```solidity
// In initiateArb on source chain
uint256 expectedUsdcOut = _quoteDestinationSwap(gBlueAmount);
uint256 minUsdcOut = (expectedUsdcOut * 9_700) / 10_000; // 3% slippage
arbMsg.minUsdcOut = minUsdcOut;
```

Option B: Use oracle price feed to calculate minimum at destination:
```solidity
function _processInboundGBlue(ArbMessage memory _arbMsg, uint256 _gBlueAmount) internal {
    // Get oracle price for gBLUE/USDC
    uint256 oraclePrice = _getOraclePrice();
    uint256 minOut = (_gBlueAmount * oraclePrice * 97) / (100 * 1e18);

    // Use minOut in swap
}
```

Option C: Time-weighted average price (TWAP) from DEX:
```solidity
// Query TWAP from pool to get manipulation-resistant price
uint256 twapPrice = IPool(POOL).observe(1800); // 30-min TWAP
uint256 minOut = calculateMinOutput(_gBlueAmount, twapPrice, slippageBps);
```

**Recommendation**: Option A is simplest and provides user control. Option C is most robust against manipulation.

---

## High Severity Issues

### H-1: No Reentrancy Guard on `lzCompose`

**Location**:
- `GBlueArbAbstract.sol:122-139`
- `GBlueArbBNB.sol:108-125`

**Description**:
The `lzCompose` function performs multiple external calls (router swaps, token transfers) without reentrancy protection:

```solidity
function lzCompose(
    address _from,
    bytes32 _guid,
    bytes calldata _message,
    address,
    bytes calldata
) external payable override {  // <-- No nonReentrant modifier
    // ...
    _processInboundGBlue(arbMsg, gBlueBalance);  // External calls inside
}
```

**Impact**:
While the LayerZero endpoint is trusted, the swap routers make external calls that could potentially be exploited through callback mechanisms, depending on the router and token implementations.

**Remediation**:
Add `nonReentrant` modifier:

```solidity
function lzCompose(
    address _from,
    bytes32 _guid,
    bytes calldata _message,
    address,
    bytes calldata
) external payable override nonReentrant {
    // ...
}
```

---

### H-2: No Recovery Mechanism for Failed Compose Execution

**Location**: Both contracts

**Description**:
When gBLUE is bridged via LayerZero OFT with compose, the token transfer succeeds first, then compose is attempted. If compose reverts (swap fails, insufficient gas, etc.), the gBLUE tokens remain in the contract with no way for users to recover them.

Currently, only the owner can rescue via `rescueTokens()`, requiring manual intervention.

**Impact**:
- User funds locked indefinitely until owner intervention
- Poor UX and trust issues
- Potential for owner to misappropriate stuck funds (centralization risk)

**Remediation**:

Add tracking for failed compose executions and user claim mechanism:

```solidity
// Add to contract state
mapping(bytes32 => ArbMessage) public failedComposeMessages;
mapping(bytes32 => uint256) public failedComposeAmounts;

event ComposeFailed(bytes32 indexed guid, address indexed user, uint256 gBlueAmount, string reason);
event FailedComposeClaimed(bytes32 indexed guid, address indexed user, uint256 gBlueAmount);

function lzCompose(
    address _from,
    bytes32 _guid,
    bytes calldata _message,
    address,
    bytes calldata
) external payable override nonReentrant {
    if (msg.sender != address(endpoint)) revert InvalidEndpoint(msg.sender);
    if (_from != GBLUE_OFT) revert InvalidComposer(_from);

    bytes memory composeMsg = OFTComposeMsgCodec.composeMsg(_message);
    ArbMessage memory arbMsg = abi.decode(composeMsg, (ArbMessage));
    uint256 gBlueBalance = IERC20(GBLUE).balanceOf(address(this));

    emit ComposeReceived(_guid, arbMsg, gBlueBalance);

    try this.processInboundGBlueExternal(arbMsg, gBlueBalance) {
        // Success - no action needed
    } catch Error(string memory reason) {
        _handleFailedCompose(_guid, arbMsg, gBlueBalance, reason);
    } catch {
        _handleFailedCompose(_guid, arbMsg, gBlueBalance, "Unknown error");
    }
}

function _handleFailedCompose(
    bytes32 _guid,
    ArbMessage memory _arbMsg,
    uint256 _gBlueAmount,
    string memory _reason
) internal {
    failedComposeMessages[_guid] = _arbMsg;
    failedComposeAmounts[_guid] = _gBlueAmount;
    emit ComposeFailed(_guid, _arbMsg.user, _gBlueAmount, _reason);
}

// External wrapper for try/catch (Solidity requirement)
function processInboundGBlueExternal(ArbMessage calldata _arbMsg, uint256 _gBlueAmount) external {
    require(msg.sender == address(this), "Only self");
    _processInboundGBlue(_arbMsg, _gBlueAmount);
}

// Allow user to claim their gBLUE from failed compose
function claimFailedCompose(bytes32 _guid) external nonReentrant {
    ArbMessage memory arbMsg = failedComposeMessages[_guid];
    uint256 amount = failedComposeAmounts[_guid];

    require(arbMsg.user == msg.sender, "Not your compose");
    require(amount > 0, "Nothing to claim");

    delete failedComposeMessages[_guid];
    delete failedComposeAmounts[_guid];

    IERC20(GBLUE).safeTransfer(msg.sender, amount);
    emit FailedComposeClaimed(_guid, msg.sender, amount);
}

// Allow user to retry the compose execution
function retryFailedCompose(bytes32 _guid) external nonReentrant {
    ArbMessage memory arbMsg = failedComposeMessages[_guid];
    uint256 amount = failedComposeAmounts[_guid];

    require(arbMsg.user == msg.sender, "Not your compose");
    require(amount > 0, "Nothing to retry");

    delete failedComposeMessages[_guid];
    delete failedComposeAmounts[_guid];

    _processInboundGBlue(arbMsg, amount);
}
```

---

## Medium Severity Issues

### M-1: Excess Native Fee Not Refunded to User

**Location**:
- `GBlueArbAbstract.sol:98-119` (`initiateArb`)
- `GBlueArbBNB.sol:85-105` (`initiateArb`)

**Description**:
Users pass `msg.value` for LayerZero bridge fees. If they overpay, the excess remains in the contract rather than being refunded.

```solidity
function initiateArb(uint256 _usdcAmount, uint256 _minGBlueOut, ExecutionMode _mode) external payable nonReentrant {
    // ...
    _bridgeGBlueToPeer(gBlueAmount, arbMsg, msg.value);  // Entire msg.value used
}
```

**Impact**:
Users lose excess native tokens. While individual losses may be small, this accumulates over time.

**Remediation**:

Option A: Quote and refund excess:
```solidity
function initiateArb(uint256 _usdcAmount, uint256 _minGBlueOut, ExecutionMode _mode) external payable nonReentrant {
    // ... swap logic ...

    // Quote exact fee needed
    (uint256 nativeFee, ) = _quoteBridgeFee(gBlueAmount, arbMsg);
    require(msg.value >= nativeFee, "Insufficient fee");

    _bridgeGBlueToPeer(gBlueAmount, arbMsg, nativeFee);

    // Refund excess
    uint256 excess = msg.value - nativeFee;
    if (excess > 0) {
        (bool ok, ) = payable(msg.sender).call{value: excess}("");
        require(ok, "Refund failed");
    }
}

function _quoteBridgeFee(uint256 _gBlueAmount, ArbMessage memory _arbMsg) internal view returns (uint256, uint256) {
    bytes memory options = OptionsBuilder
        .newOptions()
        .addExecutorLzReceiveOption(250_000, 0)
        .addExecutorLzComposeOption(0, 1_500_000, 0);

    IOFT.SendParam memory sp = IOFT.SendParam({
        dstEid: peerEid,
        to: bytes32(uint256(uint160(peerContract))),
        amountLD: _gBlueAmount,
        minAmountLD: (_gBlueAmount * 9_900) / FEE_DENOMINATOR,
        extraOptions: options,
        composeMsg: abi.encode(_arbMsg),
        oftCmd: ""
    });

    return IOFT(GBLUE_OFT).quoteSend(sp, false);
}
```

Option B: Add public quote function for frontend:
```solidity
function quoteInitiateArb(uint256 _usdcAmount) external view returns (
    uint256 estimatedGBlue,
    uint256 nativeFeeRequired
) {
    // Quote swap output
    estimatedGBlue = _quoteSwap(_usdcAmount);

    // Quote bridge fee
    (nativeFeeRequired, ) = _quoteBridgeFee(estimatedGBlue);
}
```

---

### M-2: Zero Intermediate Slippage on BNB Swap Path

**Location**: `GBlueArbBNB.sol:157-163`

**Description**:
The USDC → WBNB → BLUE swap uses zero slippage on intermediates:

```solidity
uint256[] memory amounts = IPancakeV2Router(ROUTER).swapExactTokensForTokens(
    _usdcAmount,
    0, // <-- Zero slippage
    path,
    address(this),
    block.timestamp + 15 minutes
);
```

The comment states slippage is enforced on gBLUE output, but intermediate manipulation can still extract value.

**Impact**:
Attacker can manipulate USDC→WBNB or WBNB→BLUE legs to extract value even if final gBLUE output meets minimum.

**Remediation**:
Calculate expected intermediate outputs and enforce minimums, or use a more sophisticated routing approach:

```solidity
function _swapAndStakeOnBnb(uint256 _usdcAmount, uint256 _minGBlueOut) internal returns (uint256) {
    // Get quote first
    uint256[] memory expectedAmounts = IPancakeV2Router(ROUTER).getAmountsOut(_usdcAmount, path);
    uint256 minBlueOut = (expectedAmounts[2] * 9_700) / 10_000; // 3% slippage on BLUE

    uint256[] memory amounts = IPancakeV2Router(ROUTER).swapExactTokensForTokens(
        _usdcAmount,
        minBlueOut,
        path,
        address(this),
        block.timestamp + 15 minutes
    );
    // ...
}
```

---

### M-3: No Pause Mechanism

**Location**: Both contracts

**Description**:
If a vulnerability is discovered or market conditions are extreme, there's no way to pause contract operations.

**Remediation**:
Add OpenZeppelin's Pausable:

```solidity
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";

contract GBlueArbBNB is ILayerZeroComposer, OApp, OAppOptionsType3, ReentrancyGuard, Pausable {

    function initiateArb(...) external payable nonReentrant whenNotPaused {
        // ...
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }
}
```

Note: Consider whether `lzCompose` should be pausable. Pausing it would cause tokens to be stuck, but might be necessary in an emergency. A middle ground is to pause the swap but still allow token receipt with failed compose recovery.

---

### M-4: Hardcoded Compose Gas May Be Insufficient

**Location**:
- `GBlueArbAbstract.sol:185-188`
- `GBlueArbBNB.sol:179-182`

**Description**:
Compose execution gas is hardcoded:

```solidity
.addExecutorLzComposeOption(0, 1_500_000, 0);
```

The `setComposeOptions` admin function exists but isn't actually used in `_bridgeGBlueToPeer`.

**Impact**:
If gas costs increase or swap complexity changes, compose may fail consistently.

**Remediation**:
Use the stored `composeOptions` if set:

```solidity
function _bridgeGBlueToPeer(uint256 _gBlueAmount, ArbMessage memory _arbMsg, uint256 _nativeFee) internal {
    bytes memory options;

    if (composeOptions.length > 0) {
        options = composeOptions;
    } else {
        options = OptionsBuilder
            .newOptions()
            .addExecutorLzReceiveOption(250_000, 0)
            .addExecutorLzComposeOption(0, 1_500_000, 0);
    }

    // ... rest of function
}
```

---

## Low Severity Issues

### L-1: Unsafe ERC20 Transfer

**Location**:
- `GBlueArbAbstract.sol:246-249`
- `GBlueArbBNB.sol:246-249`

**Description**:
Direct `transfer()` is used instead of `safeTransfer()`:

```solidity
IERC20(USDC).transfer(owner(), feeAmount);
IERC20(USDC).transfer(_arbMsg.user, userAmount);
```

**Impact**:
Low for known USDC contracts, but inconsistent with the rest of the codebase which uses SafeERC20.

**Remediation**:
```solidity
IERC20(USDC).safeTransfer(owner(), feeAmount);
IERC20(USDC).safeTransfer(_arbMsg.user, userAmount);
```

---

### L-2: No View Functions for Users/Frontend

**Location**: Both contracts

**Description**:
Users and frontends have no way to:
- Quote expected output for an arb
- Determine required native fee
- Check if an arb would be profitable

**Remediation**:
Add comprehensive view functions:

```solidity
/// @notice Quote the expected output and required fee for an arb
/// @param _usdcAmount Amount of USDC to arb
/// @return estimatedGBlue Expected gBLUE from swap
/// @return nativeFeeRequired Required native token for bridge
function quoteArb(uint256 _usdcAmount) external view returns (
    uint256 estimatedGBlue,
    uint256 nativeFeeRequired
) {
    // Implementation depends on chain
}

/// @notice Check current swap rate for gBLUE
/// @param _amount Amount to check
/// @return usdcOut Expected USDC output
function quoteGBlueToUsdc(uint256 _amount) external view returns (uint256 usdcOut) {
    // Query router for quote
}
```

---

## Informational Notes

### I-1: Unlimited Token Approvals

Both contracts use `type(uint256).max` approvals:

```solidity
IERC20(USDC).approve(ROUTER, type(uint256).max);
```

This is a common pattern and acceptable for trusted protocols, but worth noting. If any approved contract is compromised, it could drain all approved tokens.

**Consideration**: Could use exact approvals per transaction, trading gas efficiency for safety.

---

### I-2: Trust Assumption in ArbMessage

The `user` field in `ArbMessage` is trusted from the source chain. A compromised or malicious peer contract could redirect funds to arbitrary addresses.

**Mitigation**: Owner controls peer configuration, so this is acceptable. Ensure peer addresses are verified thoroughly before setting.

---

### I-3: Empty `_lzReceive` Implementation

Both contracts have empty `_lzReceive`:

```solidity
function _lzReceive(Origin calldata, bytes32, bytes calldata, address, bytes calldata) internal override {
    // This contract currently relies on lzCompose via OFT, not direct lzReceive messages.
}
```

This is intentional and correct for the compose-only flow.

---

## Recommendations Summary

### Immediate (Before Mainnet)
1. **C-1**: Implement slippage protection on destination swaps
2. **H-1**: Add `nonReentrant` to `lzCompose`
3. **H-2**: Implement failed compose recovery mechanism
4. **L-1**: Replace `transfer` with `safeTransfer`

### Short Term
5. **M-1**: Add fee quoting and refund mechanism
6. **M-2**: Add intermediate slippage protection on BNB
7. **M-3**: Add pause mechanism
8. **M-4**: Wire up `composeOptions` storage to actual usage

### Nice to Have
9. **L-2**: Add view/quote functions for frontend integration

---

## Testing Recommendations

1. **Fuzz testing**: Test with random amounts, especially edge cases around decimal conversions
2. **Fork testing**: Test against mainnet forks to verify swap paths work correctly
3. **Compose failure testing**: Simulate compose failures and verify recovery works
4. **MEV simulation**: Test with sandwich attack simulations to verify slippage protection
5. **Gas testing**: Verify compose gas limits are sufficient under various conditions
6. **Rebase testing**: Test staking/unstaking around rebase boundaries (RESOLVED)

---

## Appendix: Suggested Interface Extensions

```solidity
// Add to GBlueArbTypes.sol
struct ArbMessage {
    address user;
    uint256 usdcIn;
    uint256 gBlueAmount;
    uint256 pricePaid;
    uint256 minUsdcOut;      // NEW: Slippage protection
    ExecutionMode mode;
    uint32 sourceChainId;
}

// Events for better tracking
event ArbCompleted(
    address indexed user,
    uint256 usdcIn,
    uint256 usdcOut,
    uint256 profit,
    uint256 fee
);

event ComposeFailed(
    bytes32 indexed guid,
    address indexed user,
    uint256 gBlueAmount,
    string reason
);
```
