// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { ILayerZeroComposer } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroComposer.sol";
import { OApp, Origin } from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import { OAppOptionsType3 } from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OAppOptionsType3.sol";
import { OptionsBuilder } from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ArbMessage, ExecutionMode, FEE_DENOMINATOR, IBlueStaking, IOFT, InvalidAmount, InvalidComposer, InvalidEndpoint, InvalidFeeBps, InvalidPeer, MAX_FEE_BPS, NotImplemented } from "./GBlueArbTypes.sol";
import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";

interface IPancakeV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

/// @dev Deploy on BNB Chain.
contract GBlueArbBNB is ILayerZeroComposer, OApp, OAppOptionsType3, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using OptionsBuilder for bytes;

    // Hardcoded addresses for BNB Chain
    address public constant ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    uint32 public constant LOCAL_EID = 30_102;
    uint32 public constant LOCAL_CHAIN_ID = 56;

    address public constant GBLUE = 0x158ff17474D7ACd29C13f26C5D27B293Ef0A1410;
    address public constant GBLUE_OFT = 0x33aFd795CC5db5fa42f165B273BdAb06B1B79195;
    address public constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d; // 18 decimals
    address public constant USDC_POOL = 0x962Bd449E630b0d928f308Ce63f1A21F02576057; // Stargate USDC pool on BNB

    // BNB-only swap/stake details
    address public constant BLUE = 0xa90298e5B1203A2DD0006A75EABE158989C406Fb; // 9 decimals
    address public constant STAKING = 0xD245f811d2B8e94aA4EC23D430017d7EfE390439;
    address public constant ROUTER = 0x10ED43C718714eb63d5aA57B78B54704E256024E; // Pancake V2
    address public constant WNATIVE = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c; // WBNB
    uint8 private constant USDC_DECIMALS_LOCAL = 18;
    uint8 private constant USDC_DECIMALS_ABSTRACT = 6;

    // Remote config (set once peer is deployed)
    uint32 public peerEid;
    address public peerContract;

    uint256 public feeBps = 1_000; // 10% of profit by default
    bytes public composeOptions; // TODO: confirm executor gas (sample 65k/500k) before production

    event FeeBpsUpdated(uint256 feeBps);
    event PeerUpdated(uint32 peerEid, address peer);
    event ComposeOptionsUpdated(bytes options);
    event ArbInitiated(
        address indexed user,
        uint256 usdcIn,
        uint256 minGBlueOut,
        uint256 minUsdcOut,
        ExecutionMode mode,
        uint32 dstEid
    );
    event ComposeReceived(bytes32 guid, ArbMessage arbMessage, uint256 gBlueBalance);

    constructor(address _owner) OApp(ENDPOINT, _owner) OAppOptionsType3() Ownable(_owner) {}

    // Admin
    function setPeer(uint32 _peerEid, address _peerContract) external onlyOwner {
        if (_peerContract == address(0)) revert InvalidPeer();
        peerEid = _peerEid;
        peerContract = _peerContract;
        _setPeer(_peerEid, bytes32(uint256(uint160(_peerContract))));
        emit PeerUpdated(_peerEid, _peerContract);
    }

    function setFeeBps(uint256 _feeBps) external onlyOwner {
        if (_feeBps > MAX_FEE_BPS) revert InvalidFeeBps();
        feeBps = _feeBps;
        emit FeeBpsUpdated(_feeBps);
    }

    function setComposeOptions(bytes calldata _composeOptions) external onlyOwner {
        composeOptions = _composeOptions;
        emit ComposeOptionsUpdated(_composeOptions);
        // NOTE: verify executor gas targets; defaults assumed 65k lzReceive / 500k lzCompose.
    }

    // User entrypoint (BNB origin: USDC -> BLUE -> stake -> gBLUE -> bridge)
    function initiateArb(
        uint256 _usdcAmount,
        uint256 _minGBlueOut,
        uint256 _minUsdcOut,
        ExecutionMode _mode
    ) external payable nonReentrant {
        if (_usdcAmount == 0) revert InvalidAmount();
        _requirePeerConfigured();

        IERC20(USDC).safeTransferFrom(msg.sender, address(this), _usdcAmount);

        uint256 gBlueAmount = _swapAndStakeOnBnb(_usdcAmount, _minGBlueOut);
        uint256 pricePaid = gBlueAmount == 0 ? 0 : (_usdcAmount * 1e18) / gBlueAmount;

        ArbMessage memory arbMsg = ArbMessage({
            user: msg.sender,
            usdcIn: _usdcAmount,
            gBlueAmount: gBlueAmount,
            pricePaid: pricePaid,
            minUsdcOut: _minUsdcOut,
            mode: _mode,
            sourceChainId: LOCAL_CHAIN_ID
        });

        emit ArbInitiated(msg.sender, _usdcAmount, _minGBlueOut, _minUsdcOut, _mode, peerEid);
        _bridgeGBlueToPeer(gBlueAmount, arbMsg, msg.value);
    }

    // Compose receiver on BNB (receives gBLUE bridged back or from Abstract initiation)
    function lzCompose(
        address _from,
        bytes32 _guid,
        bytes calldata _message,
        address, // _executor unused for now
        bytes calldata // _extraData unused for now
    ) external payable override nonReentrant {
        if (msg.sender != address(endpoint)) revert InvalidEndpoint(msg.sender);
        if (_from != GBLUE_OFT) revert InvalidComposer(_from);

        bytes memory composeMsg = OFTComposeMsgCodec.composeMsg(_message);
        ArbMessage memory arbMsg = abi.decode(composeMsg, (ArbMessage));

        uint256 gBlueBalance = IERC20(GBLUE).balanceOf(address(this));
        uint256 _amountLD = OFTComposeMsgCodec.amountLD(_message);
        if (_amountLD > gBlueBalance) revert InvalidAmount();
        emit ComposeReceived(_guid, arbMsg, _amountLD);
        _processInboundGBlue(arbMsg, _amountLD);
    }

    // Admin rescue
    function rescueTokens(address _token, address _to, uint256 _amount) external onlyOwner {
        IERC20(_token).safeTransfer(_to, _amount);
    }

    // Owner withdrawals
    function withdrawNative() external onlyOwner {
        uint256 bal = address(this).balance;
        (bool ok, ) = payable(owner()).call{ value: bal }("");
        require(ok, "Native transfer failed");
    }

    function withdrawToken(address _token) external onlyOwner {
        uint256 bal = IERC20(_token).balanceOf(address(this));
        IERC20(_token).safeTransfer(owner(), bal);
    }

    function _isRebaseReady() internal view returns (bool) {
        (, , uint256 epochEnd, ) = IBlueStaking(STAKING).epoch();
        return block.timestamp >= epochEnd;
    }

    function _maybeRebase() internal {
        if (_isRebaseReady()) {
            try IBlueStaking(STAKING).rebase() {} catch {
                // ignore to avoid blocking stake/unstake in race conditions
            }
        }
    }

    // Internal placeholders
    function _swapAndStakeOnBnb(uint256 _usdcAmount, uint256 _minGBlueOut) internal returns (uint256) {
        // Approve router if needed
        uint256 usdcAllowance = IERC20(USDC).allowance(address(this), ROUTER);
        if (usdcAllowance < _usdcAmount) {
            IERC20(USDC).approve(ROUTER, type(uint256).max);
        }

        address[] memory path = new address[](3);
        path[0] = USDC;
        path[1] = WNATIVE;
        path[2] = BLUE;

        uint256[] memory amounts = IPancakeV2Router(ROUTER).swapExactTokensForTokens(
            _usdcAmount,
            0, // slippage enforced on gBLUE result below
            path,
            address(this),
            block.timestamp + 15 minutes
        );

        uint256 blueReceived = amounts[amounts.length - 1];

        _maybeRebase();

        IERC20(BLUE).approve(STAKING, blueReceived);
        // Stake BLUE -> gBLUE
        uint256 gBlueReceived = IBlueStaking(STAKING).stake(address(this), blueReceived, false, true);
        if (gBlueReceived < _minGBlueOut) revert InvalidAmount();

        return gBlueReceived;
    }

    function _bridgeGBlueToPeer(uint256 _gBlueAmount, ArbMessage memory _arbMsg, uint256 _nativeFee) internal {
        if (_gBlueAmount == 0) revert InvalidAmount();

        // Always include compose options so destination lzCompose executes.
        bytes memory options = OptionsBuilder
            .newOptions()
            .addExecutorLzReceiveOption(250_000, 0)
            .addExecutorLzComposeOption(0, 1_500_000, 0); // NOTE: bump as needed; can override via setComposeOptions

        IOFT.SendParam memory sp = IOFT.SendParam({
            dstEid: peerEid,
            to: bytes32(uint256(uint160(peerContract))),
            amountLD: _gBlueAmount,
            minAmountLD: (_gBlueAmount * 9_900) / FEE_DENOMINATOR, // 1% bridge slippage buffer
            extraOptions: options,
            composeMsg: abi.encode(_arbMsg),
            oftCmd: ""
        });

        IOFT.MessagingFee memory fee = IOFT.MessagingFee({ nativeFee: _nativeFee, lzTokenFee: 0 });

        // Ensure approval for the OFT adapter to pull gBLUE.
        uint256 allowance = IERC20(GBLUE).allowance(address(this), GBLUE_OFT);
        if (allowance < _gBlueAmount) {
            IERC20(GBLUE).approve(GBLUE_OFT, type(uint256).max);
        }

        IOFT(GBLUE_OFT).send{ value: _nativeFee }(sp, fee, msg.sender);
    }

    function _processInboundGBlue(ArbMessage memory _arbMsg, uint256 _gBlueAmount) internal {
        if (_gBlueAmount == 0) revert InvalidAmount();

        try this._swapGBlueForUsdc(_arbMsg, _gBlueAmount) returns (uint256 usdcOut) {
            uint256 usdcInLocal = _scaleAmount(
                _arbMsg.usdcIn,
                _arbMsg.sourceChainId == LOCAL_CHAIN_ID ? USDC_DECIMALS_LOCAL : USDC_DECIMALS_ABSTRACT,
                USDC_DECIMALS_LOCAL
            );

            uint256 feeAmount = 0;
            if (usdcOut > usdcInLocal) {
                feeAmount = ((usdcOut - usdcInLocal) * feeBps) / FEE_DENOMINATOR;
            }
            uint256 userAmount = usdcOut - feeAmount;

            if (feeAmount > 0) {
                IERC20(USDC).safeTransfer(owner(), feeAmount);
            }

            IERC20(USDC).safeTransfer(_arbMsg.user, userAmount);
        } catch {
            // If the swap fails (including insufficient output), return gBLUE on the destination chain.
            IERC20(GBLUE).safeTransfer(_arbMsg.user, _gBlueAmount);
        }
    }

    function _swapGBlueForUsdc(ArbMessage memory _arbMsg, uint256 _gBlueAmount) external returns (uint256 usdcOut) {
        if (msg.sender != address(this)) revert InvalidEndpoint(msg.sender);

        _maybeRebase();

        IERC20(GBLUE).approve(STAKING, _gBlueAmount);
        // Unstake gBLUE -> BLUE
        uint256 blueOut = IBlueStaking(STAKING).unstake(address(this), _gBlueAmount, true, false);

        // Approve router for BLUE if needed
        uint256 allowance = IERC20(BLUE).allowance(address(this), ROUTER);
        if (allowance < blueOut) {
            IERC20(BLUE).approve(ROUTER, type(uint256).max);
        }

        address[] memory path = new address[](3);
        path[0] = BLUE;
        path[1] = WNATIVE;
        path[2] = USDC;

        uint256 minUsdcOut = _arbMsg.mode == ExecutionMode.ABORT_IF_UNPROFITABLE ? _arbMsg.minUsdcOut : 0;

        uint256[] memory amounts = IPancakeV2Router(ROUTER).swapExactTokensForTokens(
            blueOut,
            minUsdcOut,
            path,
            address(this),
            block.timestamp + 15 minutes
        );

        usdcOut = amounts[amounts.length - 1];

        if (_arbMsg.mode == ExecutionMode.ABORT_IF_UNPROFITABLE && usdcOut < _arbMsg.minUsdcOut) {
            revert InvalidAmount();
        }
    }

    function _scaleAmount(uint256 amount, uint8 fromDecimals, uint8 toDecimals) internal pure returns (uint256) {
        if (fromDecimals == toDecimals) return amount;
        if (fromDecimals < toDecimals) {
            uint256 factor = 10 ** (toDecimals - fromDecimals);
            return amount * factor;
        } else {
            uint256 factor = 10 ** (fromDecimals - toDecimals);
            return amount / factor;
        }
    }

    function _requirePeerConfigured() internal view {
        if (peerContract == address(0) || peerEid == 0) revert InvalidPeer();
    }

    // OApp receiver hook (not used for compose flow). Kept to satisfy abstract contract.
    function _lzReceive(Origin calldata, bytes32, bytes calldata, address, bytes calldata) internal override {
        // This contract currently relies on lzCompose via OFT, not direct lzReceive messages.
    }
}
