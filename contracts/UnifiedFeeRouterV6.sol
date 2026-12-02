// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IPancakeV2Router {
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external payable;
    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external;
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external;
}

interface IPancakeV3Router {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
    function unwrapWETH9(uint256 amountMinimum, address recipient) external payable;
    function refundETH() external payable;
}

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function approve(address spender, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface IWETH9Minimal {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

/**
 * @title UnifiedFeeRouterV6
 * @notice Pancake V2 / V3 / 混合（V2+V3 同一笔）统一入口，0.25% 平台费在输入资产上原子收取。
 * @dev 自包含实现（不依赖外部库），行为与 MainnetBetaFeeRouter 一致，并新增混合路由。
 */
contract UnifiedFeeRouterV6 {
    uint16 public constant FEE_BPS = 25;
    uint16 public constant BPS_BASE = 10_000;
    uint8 public constant MAX_V3_HOPS = 4;

    IPancakeV2Router public immutable pancakeV2Router;
    IPancakeV3Router public immutable pancakeV3Router;
    address public immutable WBNB;
    address public immutable feeRecipient;
    address public owner;
    bool public paused;
    uint256 private _lock = 1;

    error ZeroAddress();
    error NotOwner();
    error Paused();
    error Reentrancy();
    error InvalidV2Path();
    error InvalidV3Path();
    error MixedPathMismatch();
    error DeadlineExpired();
    error InsufficientOutput();
    error FeeOnTransferUnsupported();
    error NativeTransferFailed();
    error TokenTransferFailed();
    error TokenApproveFailed();

    event FeeCharged(address indexed user, address indexed token, uint256 feeAmount);
    event SwapExecuted(address indexed user, uint8 indexed routeVersion, address indexed tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut, uint256 feeAmount);
    event Rescued(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address v2Router, address v3Router, address wbnb, address treasury) {
        if (v2Router == address(0) || v3Router == address(0) || wbnb == address(0) || treasury == address(0)) revert ZeroAddress();
        pancakeV2Router = IPancakeV2Router(v2Router);
        pancakeV3Router = IPancakeV3Router(v3Router);
        WBNB = wbnb;
        feeRecipient = treasury;
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function pause() external onlyOwner { paused = true; }
    function unpause() external onlyOwner { paused = false; }

    function rescueToken(address token, uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        _safeTransfer(token, to, amount);
        emit Rescued(token, to, amount);
    }

    function rescueBNB(uint256 amount, address payable to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit Rescued(address(0), to, amount);
    }

    function swapExactBNBForV2Tokens(uint256 amountOutMin, address[] calldata path, uint256 deadline) external payable whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (path.length < 2 || path[0] != WBNB) revert InvalidV2Path();
        (uint256 fee, uint256 swapIn) = _takeNativeFee(msg.value);
        address tokenOut = path[path.length - 1];
        uint256 beforeBalance = IERC20Minimal(tokenOut).balanceOf(msg.sender);
        pancakeV2Router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: swapIn}(amountOutMin, path, msg.sender, deadline);
        uint256 received = IERC20Minimal(tokenOut).balanceOf(msg.sender) - beforeBalance;
        if (received < amountOutMin) revert InsufficientOutput();
        emit SwapExecuted(msg.sender, 2, address(0), tokenOut, msg.value, received, fee);
    }

    function swapExactTokensForV2BNB(uint256 amountIn, uint256 amountOutMin, address[] calldata path, uint256 deadline) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (path.length < 2 || path[path.length - 1] != WBNB) revert InvalidV2Path();
        (uint256 fee, uint256 swapIn) = _takeTokenFee(path[0], amountIn, address(pancakeV2Router), false);
        uint256 beforeBalance = msg.sender.balance;
        pancakeV2Router.swapExactTokensForETHSupportingFeeOnTransferTokens(swapIn, amountOutMin, path, msg.sender, deadline);
        uint256 received = msg.sender.balance - beforeBalance;
        if (received < amountOutMin) revert InsufficientOutput();
        emit SwapExecuted(msg.sender, 2, path[0], address(0), amountIn, received, fee);
    }

    function swapExactTokensForV2Tokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, uint256 deadline) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (path.length < 2) revert InvalidV2Path();
        (uint256 fee, uint256 swapIn) = _takeTokenFee(path[0], amountIn, address(pancakeV2Router), false);
        address tokenOut = path[path.length - 1];
        uint256 beforeBalance = IERC20Minimal(tokenOut).balanceOf(msg.sender);
        pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(swapIn, amountOutMin, path, msg.sender, deadline);
        uint256 received = IERC20Minimal(tokenOut).balanceOf(msg.sender) - beforeBalance;
        if (received < amountOutMin) revert InsufficientOutput();
        emit SwapExecuted(msg.sender, 2, path[0], tokenOut, amountIn, received, fee);
    }

    function swapExactBNBForV3Tokens(uint256 amountOutMin, bytes calldata path, uint256 deadline) external payable whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        (address tokenIn, address tokenOut) = _validateV3Path(path);
        if (tokenIn != WBNB) revert InvalidV3Path();
        (uint256 fee, uint256 swapIn) = _takeNativeFee(msg.value);
        uint256 amountOut = pancakeV3Router.exactInput{value: swapIn}(IPancakeV3Router.ExactInputParams(path, msg.sender, deadline, swapIn, amountOutMin));
        if (amountOut < amountOutMin) revert InsufficientOutput();
        pancakeV3Router.refundETH();
        emit SwapExecuted(msg.sender, 3, address(0), tokenOut, msg.value, amountOut, fee);
    }

    function swapExactTokensForV3Tokens(uint256 amountIn, uint256 amountOutMin, bytes calldata path, uint256 deadline) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        (address tokenIn, address tokenOut) = _validateV3Path(path);
        (uint256 fee, uint256 swapIn) = _takeTokenFee(tokenIn, amountIn, address(pancakeV3Router), true);
        uint256 amountOut = pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(path, msg.sender, deadline, swapIn, amountOutMin));
        if (amountOut < amountOutMin) revert InsufficientOutput();
        emit SwapExecuted(msg.sender, 3, tokenIn, tokenOut, amountIn, amountOut, fee);
    }

    function swapExactTokensForV3BNB(uint256 amountIn, uint256 amountOutMin, bytes calldata path, uint256 deadline) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        (address tokenIn, address tokenOut) = _validateV3Path(path);
        if (tokenOut != WBNB) revert InvalidV3Path();
        (uint256 fee, uint256 swapIn) = _takeTokenFee(tokenIn, amountIn, address(pancakeV3Router), true);
        uint256 amountOut = pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(path, address(this), deadline, swapIn, amountOutMin));
        if (amountOut < amountOutMin) revert InsufficientOutput();
        IWETH9Minimal(WBNB).withdraw(amountOut);
        (bool sent,) = msg.sender.call{value: amountOut}("");
        if (!sent) revert NativeTransferFailed();
        emit SwapExecuted(msg.sender, 3, tokenIn, address(0), amountIn, amountOut, fee);
    }

    /**
     * @notice 混合路由：V2 段与 V3 段在同一笔交易内顺序成交。
     * @param v2Path  Pancake V2 路径（>=2 个地址）
     * @param v3Path  Pancake V3 打包路径（20 字节地址 + 3 字节费率，最多 4 跳）
     * @param v2First true = 先 V2 再 V3；false = 先 V3 再 V2
     */
    function swapExactTokensForMixedTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata v2Path,
        bytes calldata v3Path,
        bool v2First,
        uint256 deadline
    ) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (v2Path.length < 2) revert InvalidV2Path();
        (address v3In, address v3Out) = _validateV3Path(v3Path);
        address tokenIn = v2First ? v2Path[0] : v3In;
        address tokenOut = v2First ? v3Out : v2Path[v2Path.length - 1];
        address mid = v2First ? v3In : v3Out;
        if (v2First) {
            if (v2Path[v2Path.length - 1] != v3In) revert MixedPathMismatch();
        } else {
            if (v3Out != v2Path[0]) revert MixedPathMismatch();
        }
        if (tokenIn == address(0) || tokenOut == address(0) || mid == address(0) || mid == tokenIn || mid == tokenOut) revert InvalidV2Path();

        (uint256 fee, uint256 swapIn) = _takeTokenFee(tokenIn, amountIn, v2First ? address(pancakeV2Router) : address(pancakeV3Router), !v2First);

        uint256 beforeMid = IERC20Minimal(mid).balanceOf(address(this));
        if (v2First) {
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(swapIn, 0, v2Path, address(this), deadline);
        } else {
            pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, address(this), deadline, swapIn, 0));
        }
        uint256 midAmount = IERC20Minimal(mid).balanceOf(address(this)) - beforeMid;
        if (midAmount == 0) revert InsufficientOutput();

        uint256 amountOut;
        if (v2First) {
            _forceApprove(mid, address(pancakeV3Router), midAmount);
            amountOut = pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, msg.sender, deadline, midAmount, amountOutMin));
            _forceApprove(mid, address(pancakeV3Router), 0);
            if (amountOut < amountOutMin) revert InsufficientOutput();
        } else {
            _forceApprove(mid, address(pancakeV2Router), midAmount);
            uint256 beforeOut = IERC20Minimal(tokenOut).balanceOf(msg.sender);
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(midAmount, amountOutMin, v2Path, msg.sender, deadline);
            _forceApprove(mid, address(pancakeV2Router), 0);
            amountOut = IERC20Minimal(tokenOut).balanceOf(msg.sender) - beforeOut;
            if (amountOut < amountOutMin) revert InsufficientOutput();
        }
        _refundDust(mid, msg.sender);
        emit SwapExecuted(msg.sender, 4, tokenIn, tokenOut, amountIn, amountOut, fee);
    }

    /**
     * @notice BNB 进 + V2/V3 混合：先包成 WBNB 再按 v2First 顺序成交，输出发到 msg.sender。
     */
    function swapExactBNBForMixedTokens(
        uint256 amountOutMin,
        address[] calldata v2Path,
        bytes calldata v3Path,
        bool v2First,
        uint256 deadline
    ) external payable whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (msg.value == 0 || v2Path.length < 2) revert InvalidV2Path();
        (address v3In, address v3Out) = _validateV3Path(v3Path);
        address mid;
        address tokenOut;
        if (v2First) {
            if (v2Path[0] != WBNB) revert InvalidV2Path();
            if (v2Path[v2Path.length - 1] != v3In) revert MixedPathMismatch();
            mid = v3In;
            tokenOut = v3Out;
        } else {
            if (v3In != WBNB) revert InvalidV3Path();
            if (v3Out != v2Path[0]) revert MixedPathMismatch();
            mid = v3Out;
            tokenOut = v2Path[v2Path.length - 1];
        }
        if (mid == address(0) || tokenOut == address(0) || mid == WBNB || mid == tokenOut) revert InvalidV2Path();

        (uint256 fee, uint256 swapIn) = _takeNativeFee(msg.value);
        IWETH9Minimal(WBNB).deposit{value: swapIn}();

        uint256 beforeMid = IERC20Minimal(mid).balanceOf(address(this));
        if (v2First) {
            _forceApprove(WBNB, address(pancakeV2Router), swapIn);
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(swapIn, 0, v2Path, address(this), deadline);
            _forceApprove(WBNB, address(pancakeV2Router), 0);
        } else {
            _forceApprove(WBNB, address(pancakeV3Router), swapIn);
            pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, address(this), deadline, swapIn, 0));
            _forceApprove(WBNB, address(pancakeV3Router), 0);
        }
        uint256 midAmount = IERC20Minimal(mid).balanceOf(address(this)) - beforeMid;
        if (midAmount == 0) revert InsufficientOutput();

        uint256 amountOut;
        if (v2First) {
            _forceApprove(mid, address(pancakeV3Router), midAmount);
            amountOut = pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, msg.sender, deadline, midAmount, amountOutMin));
            _forceApprove(mid, address(pancakeV3Router), 0);
        } else {
            _forceApprove(mid, address(pancakeV2Router), midAmount);
            uint256 beforeOut = IERC20Minimal(tokenOut).balanceOf(msg.sender);
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(midAmount, amountOutMin, v2Path, msg.sender, deadline);
            _forceApprove(mid, address(pancakeV2Router), 0);
            amountOut = IERC20Minimal(tokenOut).balanceOf(msg.sender) - beforeOut;
        }
        if (amountOut < amountOutMin) revert InsufficientOutput();
        _refundDust(mid, msg.sender);
        emit SwapExecuted(msg.sender, 4, address(0), tokenOut, msg.value, amountOut, fee);
    }

    /**
     * @notice 币进 + V2/V3 混合 + BNB 出：两段都在本合约内完成，最后解包 WBNB 发 BNB。
     */
    function swapExactTokensForMixedBNB(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata v2Path,
        bytes calldata v3Path,
        bool v2First,
        uint256 deadline
    ) external whenNotPaused nonReentrant {
        _checkDeadline(deadline);
        if (v2Path.length < 2) revert InvalidV2Path();
        (address v3In, address v3Out) = _validateV3Path(v3Path);
        address tokenIn;
        address mid;
        if (v2First) {
            if (v2Path[v2Path.length - 1] != v3In) revert MixedPathMismatch();
            if (v3Out != WBNB) revert InvalidV3Path();
            tokenIn = v2Path[0];
            mid = v3In;
        } else {
            if (v3Out != v2Path[0]) revert MixedPathMismatch();
            if (v2Path[v2Path.length - 1] != WBNB) revert InvalidV2Path();
            tokenIn = v3In;
            mid = v3Out;
        }
        if (tokenIn == address(0) || mid == address(0) || tokenIn == WBNB || mid == WBNB || mid == tokenIn) revert InvalidV2Path();

        (uint256 fee, uint256 swapIn) = _takeTokenFee(tokenIn, amountIn, v2First ? address(pancakeV2Router) : address(pancakeV3Router), !v2First);

        uint256 beforeMid = IERC20Minimal(mid).balanceOf(address(this));
        if (v2First) {
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(swapIn, 0, v2Path, address(this), deadline);
        } else {
            pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, address(this), deadline, swapIn, 0));
        }
        uint256 midAmount = IERC20Minimal(mid).balanceOf(address(this)) - beforeMid;
        if (midAmount == 0) revert InsufficientOutput();

        uint256 beforeWbnb = IERC20Minimal(WBNB).balanceOf(address(this));
        if (v2First) {
            _forceApprove(mid, address(pancakeV3Router), midAmount);
            pancakeV3Router.exactInput(IPancakeV3Router.ExactInputParams(v3Path, address(this), deadline, midAmount, 0));
            _forceApprove(mid, address(pancakeV3Router), 0);
        } else {
            _forceApprove(mid, address(pancakeV2Router), midAmount);
            pancakeV2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(midAmount, 0, v2Path, address(this), deadline);
            _forceApprove(mid, address(pancakeV2Router), 0);
        }
        uint256 wbnbOut = IERC20Minimal(WBNB).balanceOf(address(this)) - beforeWbnb;
        if (wbnbOut == 0 || wbnbOut < amountOutMin) revert InsufficientOutput();

        IWETH9Minimal(WBNB).withdraw(wbnbOut);
        (bool sent,) = msg.sender.call{value: wbnbOut}("");
        if (!sent) revert NativeTransferFailed();
        _refundDust(mid, msg.sender);
        emit SwapExecuted(msg.sender, 4, tokenIn, address(0), amountIn, wbnbOut, fee);
    }

    function _refundDust(address token, address to) private {
        if (token == address(0)) return;
        uint256 dust = IERC20Minimal(token).balanceOf(address(this));
        if (dust == 0) return;
        _safeTransfer(token, to, dust);
    }

    function _takeNativeFee(uint256 amountIn) private returns (uint256 fee, uint256 swapIn) {
        fee = (amountIn * FEE_BPS) / BPS_BASE;
        swapIn = amountIn - fee;
        if (fee == 0) return (fee, swapIn);
        (bool ok,) = feeRecipient.call{value: fee}("");
        if (!ok) revert NativeTransferFailed();
        emit FeeCharged(msg.sender, address(0), fee);
    }

    function _takeTokenFee(address tokenIn, uint256 amountIn, address router, bool rejectFeeOnTransfer) private returns (uint256 fee, uint256 swapIn) {
        if (amountIn == 0) revert InvalidV2Path();
        uint256 beforeBalance = IERC20Minimal(tokenIn).balanceOf(address(this));
        _safeTransferFrom(tokenIn, msg.sender, address(this), amountIn);
        uint256 actualIn = IERC20Minimal(tokenIn).balanceOf(address(this)) - beforeBalance;
        if (rejectFeeOnTransfer && actualIn != amountIn) revert FeeOnTransferUnsupported();
        fee = (actualIn * FEE_BPS) / BPS_BASE;
        swapIn = actualIn - fee;
        if (fee > 0) {
            _safeTransfer(tokenIn, feeRecipient, fee);
            emit FeeCharged(msg.sender, tokenIn, fee);
        }
        _forceApprove(tokenIn, router, swapIn);
    }

    function _checkDeadline(uint256 deadline) private view {
        if (block.timestamp > deadline) revert DeadlineExpired();
    }

    function _validateV3Path(bytes calldata path) private pure returns (address tokenIn, address tokenOut) {
        if (path.length < 43 || (path.length - 20) % 23 != 0 || (path.length - 20) / 23 > MAX_V3_HOPS) revert InvalidV3Path();
        assembly ("memory-safe") {
            tokenIn := shr(96, calldataload(path.offset))
            tokenOut := shr(96, calldataload(add(path.offset, sub(path.length, 20))))
        }
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidV3Path();
    }

    function _safeTransfer(address token, address to, uint256 value) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(IERC20Minimal.transfer.selector, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TokenTransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(IERC20Minimal.transferFrom.selector, from, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TokenTransferFailed();
    }

    function _forceApprove(address token, address spender, uint256 value) private {
        (bool ok0, bytes memory d0) = token.call(abi.encodeWithSelector(IERC20Minimal.approve.selector, spender, uint256(0)));
        if (!ok0 || (d0.length != 0 && !abi.decode(d0, (bool)))) revert TokenApproveFailed();
        (bool ok1, bytes memory d1) = token.call(abi.encodeWithSelector(IERC20Minimal.approve.selector, spender, value));
        if (!ok1 || (d1.length != 0 && !abi.decode(d1, (bool)))) revert TokenApproveFailed();
    }

    receive() external payable {}
}
