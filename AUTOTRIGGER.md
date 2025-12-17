# Auto-Triggering Rebase Before Staking/Unstaking

`BlueStaking` keeps an `epoch` timer. When `epoch.end <= block.timestamp`, a rebase must run before other state-changing calls or downstream flows can revert. This guide shows how to (1) detect that a rebase is due, (2) safely attempt it, and (3) proceed with stake/unstake logic.

## Detecting When a Rebase Is Due

`epoch` is a public variable, so Solidity generates a getter returning `(length, number, end, distribute)`. A rebase is ready when `block.timestamp >= end`.

```solidity
function isRebaseReady(IBlueStaking staking) internal view returns (bool) {
    (, , uint256 epochEnd, ) = staking.epoch();
    return block.timestamp >= epochEnd;
}
```

Note: `secondsToNextEpoch()` reverts once the epoch is overdue because it underflows; rely on the `epoch.end` check instead.

## Safe Autotrigger Flow

Call `_maybeRebase()` before any stake/unstake. Wrap the call in `try/catch` so that a failed rebase attempt does not block the primary action.

```solidity
function _maybeRebase(IBlueStaking staking) internal returns (uint256 bounty) {
    if (isRebaseReady(staking)) {
        try staking.rebase() returns (uint256 b) {
            bounty = b; // optional: surface bounty info to callers
        } catch {
            // swallow to avoid blocking stake/unstake
        }
    }
}

function autoStake(
    IBlueStaking staking,
    IERC20 blue,
    uint256 amount,
    bool rebasing, // true -> receive sBLUE, false -> gBLUE
    bool claim    // claim immediately if warmup is zero
) external returns (uint256 staked) {
    _maybeRebase(staking);
    blue.transferFrom(msg.sender, address(this), amount);
    blue.approve(address(staking), amount);
    staked = staking.stake(msg.sender, amount, rebasing, claim);
}

function autoUnstake(
    IBlueStaking staking,
    uint256 amount,
    bool rebasing // true -> input is sBLUE, false -> input is gBLUE
) external returns (uint256 returned) {
    _maybeRebase(staking);
    // rebase already attempted, so pass `_trigger = false`
    returned = staking.unstake(msg.sender, amount, false, rebasing);
}
```

- If you prefer to let `BlueStaking` handle the rebase during `unstake`, pass `_trigger = true` instead of calling `_maybeRebase()`.
- The same `_maybeRebase()` helper can be called by automation keepers or bot code before batching multiple staking operations.

## Interfaces Needed in the Autotrigger Contract

Paste these in your automation contract (Solidity ≥0.7.5) so it can query the epoch, trigger rebase, and call stake/unstake.

```solidity
interface IERC20 {
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function transfer(address to, uint256 value) external returns (bool);
    function approve(address spender, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IBlueStaking {
    struct Epoch {
        uint256 length;    // seconds per epoch
        uint256 number;    // epoch index
        uint256 end;       // timestamp when the current epoch ends
        uint256 distribute;
    }

    function epoch() external view returns (uint256 length, uint256 number, uint256 end, uint256 distribute);
    function rebase() external returns (uint256);

    function stake(
        address _to,
        uint256 _amount,
        bool _rebasing,
        bool _claim
    ) external returns (uint256);

    function unstake(
        address _to,
        uint256 _amount,
        bool _trigger,
        bool _rebasing
    ) external returns (uint256);
}
```

With these pieces, any staking automation (on-chain helper contract or off-chain keeper) can ensure the rebase is cleared before executing stake/unstake transactions, preventing reverts when an epoch has elapsed.
