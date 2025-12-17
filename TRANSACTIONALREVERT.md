# Transactional Revert Pattern for Cross-Chain Arbitrage

## Overview

This document outlines a Solidity pattern for executing multi-step arbitrage operations on a destination chain, with automatic rollback if the operation doesn't meet profitability requirements. The pattern ensures users always receive tokens—either the arbitrage output or their original tokens if the arbitrage fails.

## Core Concept

Solidity's `try/catch` mechanism only works with **external calls**. When an external call reverts, all state changes within that call are automatically rolled back by the EVM, but the parent function continues execution. This allows us to attempt a complex operation and gracefully handle failure.

## Architecture

### Two-Function Structure

1. **Arbitrage Executor** (`external` function): Contains all swap logic and a final profitability check. Reverts if the check fails.
2. **Bridge Receiver** (entry point): Wraps the executor in a try/catch, handles success and failure paths.

### Why External Calls?

`try/catch` only works with:
- Calls to other contracts
- `this.functionName()` (external call to self)
- Contract creation (`new Contract()`)

Internal function calls cannot be wrapped in try/catch.

## Implementation

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract CrossChainArbitrageReceiver {
    using SafeERC20 for IERC20;

    // ============================================
    // EVENTS
    // ============================================
    
    event ArbitrageSucceeded(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );
    
    event ArbitrageFailed(
        address indexed user,
        address indexed token,
        uint256 amount,
        string reason
    );
    
    event ArbitragePanicked(
        address indexed user,
        address indexed token,
        uint256 amount,
        uint256 panicCode
    );
    
    event ArbitrageFailedLowLevel(
        address indexed user,
        address indexed token,
        uint256 amount,
        bytes data
    );

    // ============================================
    // ARBITRAGE EXECUTOR
    // ============================================
    
    /**
     * @notice Executes the arbitrage operation
     * @dev This function MUST be external to work with try/catch
     * @dev Reverts if final output doesn't meet minimum requirements
     * @param tokenIn The input token received from bridge
     * @param amountIn Amount of input tokens
     * @param tokenOut Expected output token
     * @param minAmountOut Minimum acceptable output (reverts if not met)
     * @return amountOut Actual output amount if successful
     */
    function executeArbitrage(
        address tokenIn,
        uint256 amountIn,
        address tokenOut,
        uint256 minAmountOut
    ) external returns (uint256 amountOut) {
        // IMPORTANT: This function should only be callable by the contract itself
        require(msg.sender == address(this), "Only self-call allowed");
        
        // ----------------------------------------
        // Step 1: Initial setup/conversions
        // ----------------------------------------
        // Example: Unwrap WETH, convert stablecoins, etc.
        
        // ----------------------------------------
        // Step 2: Execute swap(s)
        // ----------------------------------------
        // Example: Swap through DEX A
        // uint256 intermediateAmount = dexA.swap(tokenIn, intermediateToken, amountIn);
        
        // Example: Swap through DEX B  
        // amountOut = dexB.swap(intermediateToken, tokenOut, intermediateAmount);
        
        // ----------------------------------------
        // Step 3: Final balance check
        // ----------------------------------------
        amountOut = IERC20(tokenOut).balanceOf(address(this));
        
        // ----------------------------------------
        // CRITICAL: Final profitability check
        // If this fails, ALL above operations are rolled back
        // ----------------------------------------
        require(amountOut >= minAmountOut, "Insufficient output amount");
        
        return amountOut;
    }

    // ============================================
    // BRIDGE RECEIVER / ENTRY POINT
    // ============================================
    
    /**
     * @notice Called by bridge when tokens arrive cross-chain
     * @dev Attempts arbitrage, falls back to direct transfer on failure
     * @param token The token received from the bridge
     * @param amount Amount of tokens received
     * @param payload Encoded arbitrage parameters
     */
    function onCrossChainReceive(
        address token,
        uint256 amount,
        bytes calldata payload
    ) external {
        // NOTE: Add bridge authentication here
        // require(msg.sender == bridgeAddress, "Only bridge");
        
        // Decode user parameters
        (
            address tokenOut,
            uint256 minAmountOut,
            address user
        ) = abi.decode(payload, (address, uint256, address));
        
        // Attempt the arbitrage with try/catch
        try this.executeArbitrage(
            token,
            amount,
            tokenOut,
            minAmountOut
        ) returns (uint256 amountOut) {
            // ========================================
            // SUCCESS PATH
            // Arbitrage completed profitably
            // ========================================
            
            IERC20(tokenOut).safeTransfer(user, amountOut);
            
            emit ArbitrageSucceeded(
                user,
                token,
                tokenOut,
                amount,
                amountOut
            );
            
        } catch Error(string memory reason) {
            // ========================================
            // FAILURE PATH: Revert with reason
            // require() or revert() with message
            // ========================================
            
            IERC20(token).safeTransfer(user, amount);
            
            emit ArbitrageFailed(user, token, amount, reason);
            
        } catch Panic(uint256 code) {
            // ========================================
            // FAILURE PATH: Panic
            // Arithmetic overflow, division by zero, etc.
            // ========================================
            // Panic codes:
            // 0x01 - assert failure
            // 0x11 - arithmetic overflow/underflow
            // 0x12 - division by zero
            // 0x21 - invalid enum value
            // 0x22 - storage byte array encoding error
            // 0x31 - pop on empty array
            // 0x32 - array index out of bounds
            // 0x41 - too much memory allocation
            // 0x51 - zero-initialized function pointer
            
            IERC20(token).safeTransfer(user, amount);
            
            emit ArbitragePanicked(user, token, amount, code);
            
        } catch (bytes memory lowLevelData) {
            // ========================================
            // FAILURE PATH: Low-level revert
            // Custom errors, low-level reverts, etc.
            // ========================================
            
            IERC20(token).safeTransfer(user, amount);
            
            emit ArbitrageFailedLowLevel(user, token, amount, lowLevelData);
        }
    }
}
```

## Critical Implementation Notes

### 1. Token Flow Matters

Tokens must be received by the contract **before** the try block, not inside the `executeArbitrage` function. If token receipt happens inside the external call and it reverts, you lose track of the tokens.

```
✅ CORRECT FLOW:
Bridge → Contract receives tokens → try executeArbitrage() → catch sends original tokens

❌ INCORRECT FLOW:  
try { receive tokens → execute arb } catch { ??? tokens are gone }
```

### 2. Self-Call Protection

The `executeArbitrage` function should only be callable by the contract itself:

```solidity
require(msg.sender == address(this), "Only self-call allowed");
```

This prevents external actors from calling it directly and potentially exploiting intermediate states.

### 3. Gas Considerations

- External calls have ~2600 gas overhead for the call itself
- Failed transactions still consume gas up to the point of failure
- Consider setting reasonable gas limits for the arbitrage execution

### 4. Reentrancy

The try/catch pattern with `this.call()` creates a new execution context. Standard reentrancy guards should still be applied where appropriate.

### 5. State Between Calls

Any state changes made in the parent function **before** the try block persist regardless of whether the try succeeds or fails. Only state changes inside the external call are rolled back on revert.

## Error Handling Reference

| Catch Type | Triggered By | Example |
|------------|--------------|---------|
| `Error(string)` | `require(false, "msg")`, `revert("msg")` | Profitability check failed |
| `Panic(uint256)` | Overflow, divide by zero, assert | Math error in swap calculation |
| `(bytes)` | Custom errors, low-level reverts | DEX-specific error returns |

## Testing Checklist

- [ ] Successful arbitrage transfers output tokens to user
- [ ] Failed profitability check returns original tokens to user
- [ ] Arithmetic errors in swaps return original tokens to user
- [ ] DEX reverts return original tokens to user
- [ ] Events are emitted correctly for all paths
- [ ] External direct calls to `executeArbitrage` are blocked
- [ ] Gas limits are appropriate for expected swap complexity

## Extensions

### Adding Slippage Protection Per Swap

```solidity
function executeArbitrage(...) external returns (uint256) {
    uint256 intermediate = dexA.swap(...);
    require(intermediate >= minIntermediateAmount, "Swap 1 slippage");
    
    uint256 output = dexB.swap(...);
    require(output >= minAmountOut, "Final output insufficient");
    
    return output;
}
```

### Multiple Output Scenarios

```solidity
try this.executeArbitrage(...) returns (uint256 amountOut) {
    // success
} catch {
    // Could attempt alternative route here before falling back
    try this.executeAlternativeRoute(...) returns (uint256 altAmount) {
        // alternative succeeded
    } catch {
        // all routes failed, return original tokens
        IERC20(token).safeTransfer(user, amount);
    }
}
```

### Partial Execution (Advanced)

For cases where you want to keep partial results, the executor would need to return status information and not revert, which requires a different pattern (return values instead of reverts).
