# gBLUE Cross-Chain Arbitrage System

## Overview

This system automates arbitrage between gBLUE on Abstract chain and BLUE on BNB Chain. Users deposit USDC on the chain where the token is cheaper, and the system handles buying, bridging, selling, and returning proceeds automatically.

gBLUE is governance BLUE - a wrapped, staked version of BLUE. The price relationship is:

```
gBLUE_price = BLUE_price × staking_index
```

The staking index always increases, making gBLUE worth progressively more BLUE over time.

## Architecture

### Contracts

| Contract | Chain | Purpose |
|----------|-------|---------|
| `ArbInitiatorBNB` | BNB Chain | Entry point for arbs starting on BNB |
| `ArbReceiverBNB` | BNB Chain | Receives returning USDC (Stargate) or gBLUE (abort) |
| `ArbInitiatorAbstract` | Abstract | Entry point for arbs starting on Abstract |
| `ArbReceiverAbstract` | Abstract | Receives bridged gBLUE + executes arb logic |

In practice, the Initiator and Receiver on each chain can be combined into a single contract.

### External Dependencies

- **gBLUE OFT**: Existing LayerZero OFT bridge for gBLUE (already deployed)
- **Stargate**: USDC bridging for returning profits
- **BLUE-BNB LP**: DEX pool on BNB Chain
- **gBLUE-ETH LP**: DEX pool on Abstract

## User Flow

### Starting from BNB (when BLUE is cheaper on BNB)

```
User deposits USDC on BNB
        │
        ▼
ArbInitiatorBNB:
  1. Collect protocol fee (% of USDC)
  2. Swap USDC → BLUE via BLUE-BNB pool
  3. Stake BLUE → gBLUE
  4. Record effective price paid per gBLUE
  5. Bridge gBLUE to Abstract via LZ OFT
     - Include composed message with:
       • User address
       • Price paid per gBLUE
       • Execution mode (force execute OR abort if unprofitable)
        │
        ▼
ArbReceiverAbstract (via lzCompose):
  1. Receive gBLUE + composed message
  2. Check current gBLUE price on Abstract
  3. Decision based on execution mode:
  
     IF mode = FORCE_EXECUTE:
       → Always sell gBLUE → USDC
       → Bridge USDC back via Stargate
       
     IF mode = ABORT_IF_UNPROFITABLE:
       → IF current_price > price_paid:
           Sell gBLUE → USDC
           Bridge USDC back via Stargate
       → ELSE:
           Bridge gBLUE back to BNB via LZ OFT
        │
        ▼
ArbReceiverBNB:
  - IF USDC arrives (from Stargate):
      Send USDC to user
      
  - IF gBLUE arrives (abort path):
      Unstake gBLUE → BLUE
      Sell BLUE → USDC
      Send USDC to user
```

### Starting from Abstract (when gBLUE is cheaper on Abstract)

```
User deposits USDC on Abstract
        │
        ▼
ArbInitiatorAbstract:
  1. Collect protocol fee (% of USDC)
  2. Swap USDC → gBLUE via gBLUE-ETH pool
  3. Record effective price paid per gBLUE
  4. Bridge gBLUE to BNB via LZ OFT
     - Include composed message with:
       • User address
       • Price paid per gBLUE
       • Execution mode
        │
        ▼
ArbReceiverBNB (via lzCompose):
  1. Receive gBLUE + composed message
  2. Unstake gBLUE → BLUE
  3. Check current BLUE price, calculate equivalent gBLUE price
  4. Decision based on execution mode:
  
     IF mode = FORCE_EXECUTE:
       → Always sell BLUE → USDC
       → Bridge USDC back via Stargate
       
     IF mode = ABORT_IF_UNPROFITABLE:
       → IF calculated_price > price_paid:
           Sell BLUE → USDC
           Bridge USDC back via Stargate
       → ELSE:
           Stake BLUE → gBLUE
           Bridge gBLUE back to Abstract via LZ OFT
        │
        ▼
ArbReceiverAbstract:
  - IF USDC arrives (from Stargate):
      Send USDC to user
      
  - IF gBLUE arrives (abort path):
      Sell gBLUE → USDC
      Send USDC to user
```

## Execution Modes

Users choose their execution mode when initiating the arb:

### FORCE_EXECUTE
- Always completes the arb regardless of price movement
- User accepts the risk of potential loss if price moves against them
- Simpler flow, fewer bridge transactions
- Best for: Users confident in the spread, or when spread is very large

### ABORT_IF_UNPROFITABLE
- Checks destination price before executing
- If no longer profitable, returns gBLUE to source chain and sells there
- User still loses gas/bridge fees but preserves principal
- Best for: Risk-averse users, smaller spreads

## Protocol Fee Structure

The protocol takes a fee to sustain development and operations.

### Fee Collection Point
- Fee is collected **upfront** when user deposits USDC
- Deducted before any swaps occur
- Simple and predictable for users

### Fee Calculation
```solidity
uint256 protocolFee = (usdcAmount * feeBps) / 10000;
uint256 arbAmount = usdcAmount - protocolFee;
```

### Fee Parameters
| Parameter | Description | Example |
|-----------|-------------|---------|
| `feeBps` | Fee in basis points | 50 = 0.5% |
| `feeRecipient` | Address receiving fees | Protocol multisig |

### Fee Administration
- `feeBps` adjustable by owner (with reasonable cap, e.g., 500 bps max)
- `feeRecipient` adjustable by owner
- Events emitted on fee changes for transparency

## Composed Message Structure

Data sent with gBLUE bridge:

```solidity
struct ArbMessage {
    address user;           // Original user to receive proceeds
    uint256 pricePaid;      // Price paid per gBLUE in USDC (18 decimals)
    uint8 executionMode;    // 0 = FORCE_EXECUTE, 1 = ABORT_IF_UNPROFITABLE
    uint32 sourceChainId;   // To know where to return funds
}

// Encoded as:
bytes memory composeMsg = abi.encode(
    user,
    pricePaid,
    executionMode,
    sourceChainId
);
```

## LayerZero Integration

### OFT Composed Messages

The existing gBLUE OFT supports composed messages natively via the `SendParam` struct:

```solidity
SendParam memory params = SendParam({
    dstEid: destinationEndpointId,
    to: bytes32(uint256(uint160(receiverContract))),
    amountLD: gBLUEAmount,
    minAmountLD: gBLUEAmount * 99 / 100,
    extraOptions: options,
    composeMsg: abi.encode(user, pricePaid, executionMode, sourceChainId),
    oftCmd: ""
});

gBLUE.send{value: lzFee}(params, messagingFee, refundAddress);
```

### Gas Options

Must specify gas for both `lzReceive` (token receipt) and `lzCompose` (arb logic):

```solidity
bytes memory options = OptionsBuilder.newOptions()
    .addExecutorLzReceiveOption(65000, 0)
    .addExecutorLzComposeOption(0, 500000, 0);
```

The compose gas needs to cover:
- Price checking
- DEX swap
- Stargate bridge call OR gBLUE bridge back

### Receiver Implementation

```solidity
contract ArbReceiver is IOAppComposer {
    function lzCompose(
        address _oApp,
        bytes32 _guid,
        bytes calldata _message,
        address _executor,
        bytes calldata _extraData
    ) external payable override {
        require(_oApp == gBLUE_OFT, "Invalid OApp");
        require(msg.sender == lzEndpoint, "Unauthorized");
        
        // Decode amount received
        uint256 amountLD = OFTComposeMsgCodec.amountLD(_message);
        
        // Decode custom payload
        bytes memory payload = OFTComposeMsgCodec.composeMsg(_message);
        (address user, uint256 pricePaid, uint8 mode, uint32 srcChain) = 
            abi.decode(payload, (address, uint256, uint8, uint32));
        
        // Execute arb logic...
    }
}
```

## Stargate Integration

For bridging USDC back to the source chain:

```solidity
IStargateRouter.swap{value: stargateNativeFee}(
    dstChainId,              // Destination chain
    srcPoolId,               // USDC pool ID on source
    dstPoolId,               // USDC pool ID on destination
    payable(msg.sender),     // Refund address
    amountUSDC,              // Amount to bridge
    minAmountUSDC,           // Min receive (slippage)
    IStargateRouter.lzTxObj(0, 0, "0x"),
    abi.encodePacked(receiverContract),
    bytes("")                // No payload needed
);
```

The receiver contract on the source chain implements `sgReceive()` to handle incoming USDC and forward to user.

## Contract Interfaces

### ArbInitiator

```solidity
interface IArbInitiator {
    enum ExecutionMode { FORCE_EXECUTE, ABORT_IF_UNPROFITABLE }
    
    /// @notice Initiate an arbitrage
    /// @param usdcAmount Amount of USDC to use for arb
    /// @param minGBLUEOut Minimum gBLUE to receive from swap (slippage protection)
    /// @param minUsdcOut Minimum USDC to receive on destination (only enforced when mode = ABORT_IF_UNPROFITABLE)
    /// @param mode Execution mode for destination chain
    function initiateArb(
        uint256 usdcAmount,
        uint256 minGBLUEOut,
        uint256 minUsdcOut,
        ExecutionMode mode
    ) external payable;
    
    /// @notice Quote the LZ fee for bridging
    function quoteArbFee(
        uint256 gBLUEAmount,
        ExecutionMode mode
    ) external view returns (uint256 nativeFee);
    
    /// @notice Current protocol fee in basis points
    function feeBps() external view returns (uint256);
}
```

### ArbReceiver

```solidity
interface IArbReceiver is IOAppComposer, IStargateReceiver {
    /// @notice Called by LZ endpoint with composed message
    function lzCompose(
        address _oApp,
        bytes32 _guid,
        bytes calldata _message,
        address _executor,
        bytes calldata _extraData
    ) external payable;
    
    /// @notice Called by Stargate router with bridged USDC
    function sgReceive(
        uint16 _chainId,
        bytes memory _srcAddress,
        uint256 _nonce,
        address _token,
        uint256 amountLD,
        bytes memory payload
    ) external;
}
```

## Security Considerations

### Access Control
- Only LZ endpoint can call `lzCompose()`
- Only Stargate router can call `sgReceive()`
- Only gBLUE OFT address accepted in compose calls
- Owner functions for fee adjustments with reasonable limits

### Slippage Protection
- User specifies `minGBLUEOut` on source chain swap
- Bridge has built-in min amount
- Consider adding max slippage for destination swap

### Reentrancy
- Use ReentrancyGuard on all external entry points
- CEI pattern (Checks-Effects-Interactions)

### Price Manipulation
- User takes full risk of price movement during bridge time
- No protocol guarantees on execution price
- ABORT_IF_UNPROFITABLE mode provides partial protection

### Failed Transactions
- If `lzCompose` fails, tokens stuck in receiver contract
- Need admin rescue function or retry mechanism
- Stargate has built-in retry for failed deliveries

## Gas Estimation

Approximate gas costs per operation:

| Operation | Chain | Estimated Gas |
|-----------|-------|---------------|
| Initiate arb (swap + stake + bridge) | BNB | ~350,000 |
| lzCompose (receive + swap + stargate) | Abstract | ~450,000 |
| lzCompose (receive + bridge back) | Abstract | ~300,000 |
| sgReceive (receive + forward) | BNB | ~100,000 |
| Abort path (receive + unstake + swap) | BNB | ~400,000 |

Users must send enough native token to cover:
1. Source chain gas
2. LZ messaging fee (covers destination lzReceive + lzCompose)
3. Stargate fee (if success path)
4. Return bridge fee (if abort path) - this is tricky, see below

### Handling Return Bridge Fees

The abort path requires bridging gBLUE back, which costs LZ fees. Options:

1. **Require upfront deposit for both paths**: User pays max possible fees upfront, excess refunded
2. **Use destination chain native token**: Contract holds small reserve of native token for aborts
3. **Deduct from gBLUE**: Sell small portion of gBLUE to cover bridge fee before sending back

Recommend option 1 for simplicity and user control.

## Deployment Checklist

### BNB Chain
- [ ] Deploy ArbInitiatorBNB
- [ ] Deploy ArbReceiverBNB (or combined contract)
- [ ] Set gBLUE OFT address
- [ ] Set BLUE token address
- [ ] Set staking contract address
- [ ] Set DEX router address
- [ ] Set Stargate router address
- [ ] Set LZ endpoint address
- [ ] Set peer contracts (Abstract addresses)
- [ ] Set fee parameters
- [ ] Fund contract with BNB for abort path fees (if using option 2)

### Abstract Chain
- [ ] Deploy ArbInitiatorAbstract
- [ ] Deploy ArbReceiverAbstract (or combined contract)
- [ ] Set gBLUE OFT address
- [ ] Set DEX router address
- [ ] Set Stargate router address
- [ ] Set LZ endpoint address
- [ ] Set peer contracts (BNB addresses)
- [ ] Set fee parameters
- [ ] Fund contract with ETH for abort path fees (if using option 2)

### Configuration
- [ ] Configure LZ enforced options for compose gas
- [ ] Whitelist contracts as composers in gBLUE OFT (if required)
- [ ] Test full flow on testnet
- [ ] Verify all contracts on block explorers

## Future Enhancements

1. **Keeper Integration**: Allow keepers to trigger arbs on behalf of users for MEV protection
2. **Multi-hop Routing**: Support routing through multiple pools for better prices
3. **Flash Loan Integration**: Use flash loans to amplify arb size without user capital
4. **Price Oracle**: Add Chainlink or TWAP oracle for more reliable price checking
5. **Batched Arbs**: Aggregate multiple user arbs into single bridge transaction
