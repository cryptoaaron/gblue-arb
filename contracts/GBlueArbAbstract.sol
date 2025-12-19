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
import { ArbMessage, ExecutionMode, FEE_DENOMINATOR, IOFT, InvalidAmount, InvalidComposer, InvalidEndpoint, InvalidFeeBps, InvalidPeer, MAX_FEE_BPS, DEFAULT_MIN_BPS, NotImplemented } from "./GBlueArbTypes.sol";
import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";

interface IAboreanRouter {
    struct Route {
        address from;
        address to;
        bool stable;
        address factory;
    }

    function getAmountsOut(uint256 amountIn, Route[] calldata routes) external view returns (uint256[] memory amounts);

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        Route[] calldata routes,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

interface IWETH {
    function withdraw(uint256) external;
}

/// @dev Deploy on Abstract chain.
contract GBlueArbAbstract is ILayerZeroComposer, OApp, OAppOptionsType3, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using OptionsBuilder for bytes;

    // Hardcoded addresses for Abstract
    address public constant ENDPOINT = 0x5c6cfF4b7C49805F8295Ff73C204ac83f3bC4AE7;
    uint32 public constant LOCAL_EID = 30_324;
    uint32 public constant LOCAL_CHAIN_ID = 2_741;

    address public constant GBLUE = 0xC25714E79B694EEe7E8E8d21Dae332A797d28Ac0;
    address public constant GBLUE_OFT = 0xC25714E79B694EEe7E8E8d21Dae332A797d28Ac0;
    address public constant USDC = 0x84A71ccD554Cc1b02749b35d22F684CC8ec987e1; // 6 decimals
    address public constant USDC_POOL = 0x91a5Fe991ccB876d22847967CEd24dCd7A426e0E; // Stargate USDC pool on Abstract
    address public constant ROUTER = 0xE8142D2f82036B6FC1e79E4aE85cF53FBFfDC998; // Aborean router
    address public constant WETH = 0x3439153EB7AF838Ad19d56E1571FBD09333C2809;
    uint256 public constant NATIVE_FEE_BUFFER = 1e14; // 0.0001 ETH safety buffer
    uint256 public constant USDC_NATIVE_TOPUP = 5e6; // 5 USDC (6 decimals) to swap for native when short

    // Remote config (set once peer is deployed)
    uint32 public peerEid;
    address public peerContract;

    uint256 public feeBps = 1_000; // 10% of profit by default
    bytes public composeOptions; // TODO: confirm executor gas (sample 65k/500k) before production
    uint8 private constant USDC_DECIMALS_LOCAL = 6;
    uint8 private constant USDC_DECIMALS_BNB = 18;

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
    event ComposeIgnored(address from, address sender);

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

    // User entrypoint (Abstract origin: USDC -> gBLUE -> bridge)
    function initiateArb(
        uint256 _usdcAmount,
        uint256 _minGBlueOut,
        uint256 _minUsdcOut,
        ExecutionMode _mode
    ) external payable nonReentrant {
        if (_usdcAmount == 0) revert InvalidAmount();
        _requirePeerConfigured();

        IERC20(USDC).safeTransferFrom(msg.sender, address(this), _usdcAmount);

        uint256 gBlueAmount = _swapOnAbstract(_usdcAmount, _minGBlueOut);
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
        // For testing, send gBLUE directly to the user on BNB (no compose) until stage 2 is wired.
        _bridgeGBlueToPeer(gBlueAmount, arbMsg, msg.value);
    }

    // Compose receiver on Abstract (receives gBLUE from BNB initiation)
    function lzCompose(
        address _from,
        bytes32 _guid,
        bytes calldata _message,
        address, // _executor unused for now
        bytes calldata // _extraData unused for now
    ) external payable override nonReentrant {
        if (msg.sender != address(endpoint)) revert InvalidEndpoint(msg.sender);
        if (_from != GBLUE_OFT) revert InvalidComposer(_from);

        // Decode your custom compose message
        bytes memory composeMsg = OFTComposeMsgCodec.composeMsg(_message);
        ArbMessage memory arbMsg = abi.decode(composeMsg, (ArbMessage));

        uint256 _amountLD = OFTComposeMsgCodec.amountLD(_message);
        uint256 gBlueBalance = IERC20(GBLUE).balanceOf(address(this));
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

    // Internal placeholders
    function _swapOnAbstract(uint256 _usdcAmount, uint256 _minGBlueOut) internal returns (uint256) {
        // Approve router if needed
        uint256 allowance = IERC20(USDC).allowance(address(this), ROUTER);
        if (allowance < _usdcAmount) {
            IERC20(USDC).approve(ROUTER, type(uint256).max);
        }

        IAboreanRouter.Route[] memory routes = new IAboreanRouter.Route[](2);
        routes[0] = IAboreanRouter.Route({ from: USDC, to: WETH, stable: false, factory: address(0) });
        routes[1] = IAboreanRouter.Route({ from: WETH, to: GBLUE, stable: false, factory: address(0) });

        uint256[] memory amounts = IAboreanRouter(ROUTER).swapExactTokensForTokens(
            _usdcAmount,
            _minGBlueOut,
            routes,
            address(this),
            block.timestamp + 15 minutes
        );

        return amounts[amounts.length - 1];
    }

    function _bridgeGBlueToPeer(uint256 _gBlueAmount, ArbMessage memory _arbMsg, uint256 _nativeFee) internal {
        if (_gBlueAmount == 0) revert InvalidAmount();

        // Temporary: send directly to the user on BNB (no compose) for testing.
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
                _arbMsg.sourceChainId == LOCAL_CHAIN_ID ? USDC_DECIMALS_LOCAL : USDC_DECIMALS_BNB,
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

        // Approve router for gBLUE if needed
        uint256 allowance = IERC20(GBLUE).allowance(address(this), ROUTER);
        if (allowance < _gBlueAmount) {
            IERC20(GBLUE).approve(ROUTER, type(uint256).max);
        }

        IAboreanRouter.Route[] memory routes = new IAboreanRouter.Route[](2);
        routes[0] = IAboreanRouter.Route({ from: GBLUE, to: WETH, stable: false, factory: address(0) });
        routes[1] = IAboreanRouter.Route({ from: WETH, to: USDC, stable: false, factory: address(0) });

        uint256 minUsdcOut = _arbMsg.mode == ExecutionMode.ABORT_IF_UNPROFITABLE ? _arbMsg.minUsdcOut : 0;

        uint256[] memory amounts = IAboreanRouter(ROUTER).swapExactTokensForTokens(
            _gBlueAmount,
            minUsdcOut,
            routes,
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
