// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

/**
 * @dev Minimal OFT interface for sending gBLUE with a composed payload.
 */
interface IOFT {
    struct SendParam {
        uint32 dstEid;
        bytes32 to;
        uint256 amountLD;
        uint256 minAmountLD;
        bytes extraOptions;
        bytes composeMsg;
        bytes oftCmd;
    }

    struct MessagingFee {
        uint256 nativeFee;
        uint256 lzTokenFee;
    }

    function send(
        SendParam calldata _sendParam,
        MessagingFee calldata _fee,
        address _refundAddress
    ) external payable returns (bytes32);

    function quoteSend(SendParam calldata _sendParam, bool _payInLzToken) external view returns (MessagingFee memory);
}

interface IBlueStaking {
    struct Epoch {
        uint256 length;
        uint256 number;
        uint256 end;
        uint256 distribute;
    }

    function epoch() external view returns (uint256 length, uint256 number, uint256 end, uint256 distribute);

    function rebase() external returns (uint256);

    function stake(address _to, uint256 _amount, bool _mintBlue, bool _claim) external returns (uint256);

    function unstake(address _to, uint256 _amount, bool _claim, bool _restake) external returns (uint256);

    function index() external view returns (uint256);
}

enum ExecutionMode {
    FORCE_EXECUTE,
    ABORT_IF_UNPROFITABLE
}

struct ArbMessage {
    address user;
    uint256 usdcIn;
    uint256 gBlueAmount;
    uint256 pricePaid; // USDC per gBLUE, 18 decimals
    uint256 minUsdcOut;
    ExecutionMode mode;
    uint32 sourceChainId;
}

error InvalidEndpoint(address sender);
error InvalidComposer(address sender);
error InvalidPeer();
error InvalidFeeBps();
error InvalidAmount();
error NotImplemented(string action);

uint256 constant FEE_DENOMINATOR = 10_000;
uint256 constant MAX_FEE_BPS = 2_000; // cap at 20% of profit
uint256 constant DEFAULT_MIN_BPS = 9_500; // 1% slippage buffer
