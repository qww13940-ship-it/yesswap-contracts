// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IFlapPortal {
    struct ExactInputParams {
        address inputToken;
        address outputToken;
        uint256 inputAmount;
        uint256 minOutputAmount;
        bytes extraData;
    }
    function swapExactInput(ExactInputParams calldata params) external payable returns (uint256 outputAmount);
}

/// @title LaunchpadFeeRouter
/// @notice flap.sh 曲线买入/卖出的收费入口：0.25% 进 treasury，其余原样交给 Portal，代币/BNB 直接归用户。
contract LaunchpadFeeRouter {
    uint256 public constant FEE_BPS = 25;
    uint256 public constant BPS_BASE = 10_000;
    address public constant NATIVE = address(0);
    address public constant FLAP_PORTAL = 0xe2cE6ab80874Fa9Fa2aAE65D277Dd6B8e65C9De0;

    address public immutable feeRecipient;
    address public immutable owner;
    bool public paused;
    uint256 private _lock;

    error NotOwner();
    error Paused();
    error Reentrancy();
    error ZeroAddress();
    error InsufficientOutput();
    error NativeTransferFailed();
    error TokenTransferFailed();

    event FeeCharged(address indexed payer, uint256 amount);
    event FlapBuy(address indexed buyer, address indexed token, uint256 bnbIn, uint256 fee, uint256 tokensOut);
    event FlapSell(address indexed seller, address indexed token, uint256 tokensIn, uint256 bnbGross, uint256 fee, uint256 bnbNet);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier whenNotPaused() { if (paused) revert Paused(); _; }
    modifier nonReentrant() { if (_lock == 1) revert Reentrancy(); _lock = 1; _; _lock = 0; }

    constructor(address feeRecipient_, address owner_) {
        if (feeRecipient_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        feeRecipient = feeRecipient_;
        owner = owner_;
    }

    receive() external payable {}

    /// @notice BNB → flap 曲线代币。msg.value 全量收下，0.25% 转 treasury，其余交给 Portal，代币转给调用者。
    function buyFlapPortal(address token, uint256 minTokensOut) external payable whenNotPaused nonReentrant returns (uint256 tokensOut) {
        if (token == address(0)) revert ZeroAddress();
        if (msg.value == 0) revert InsufficientOutput();
        uint256 fee = (msg.value * FEE_BPS) / BPS_BASE;
        uint256 net = msg.value - fee;
        if (fee > 0) {
            (bool okFee,) = feeRecipient.call{value: fee}("");
            if (!okFee) revert NativeTransferFailed();
            emit FeeCharged(msg.sender, fee);
        }
        uint256 before = IERC20(token).balanceOf(address(this));
        IFlapPortal(FLAP_PORTAL).swapExactInput{value: net}(
            IFlapPortal.ExactInputParams(NATIVE, token, net, minTokensOut, "")
        );
        tokensOut = IERC20(token).balanceOf(address(this)) - before;
        if (tokensOut < minTokensOut) revert InsufficientOutput();
        if (!IERC20(token).transfer(msg.sender, tokensOut)) revert TokenTransferFailed();
        emit FlapBuy(msg.sender, token, msg.value, fee, tokensOut);
    }

    /// @notice 代币 → BNB。0.25% 从所得 BNB 中扣，其余转给调用者。
    function sellFlapPortal(address token, uint256 amountIn, uint256 minBnbOut) external whenNotPaused nonReentrant returns (uint256 bnbNet) {
        if (token == address(0) || amountIn == 0) revert ZeroAddress();
        if (!IERC20(token).transferFrom(msg.sender, address(this), amountIn)) revert TokenTransferFailed();
        _forceApprove(token, FLAP_PORTAL, amountIn);
        uint256 before = address(this).balance;
        IFlapPortal(FLAP_PORTAL).swapExactInput(
            IFlapPortal.ExactInputParams(token, NATIVE, amountIn, minBnbOut, "")
        );
        uint256 gross = address(this).balance - before;
        if (gross < minBnbOut) revert InsufficientOutput();
        uint256 fee = (gross * FEE_BPS) / BPS_BASE;
        bnbNet = gross - fee;
        if (fee > 0) {
            (bool okFee,) = feeRecipient.call{value: fee}("");
            if (!okFee) revert NativeTransferFailed();
            emit FeeCharged(msg.sender, fee);
        }
        (bool ok,) = msg.sender.call{value: bnbNet}("");
        if (!ok) revert NativeTransferFailed();
        emit FlapSell(msg.sender, token, amountIn, gross, fee, bnbNet);
    }

    function setPaused(bool value) external onlyOwner { paused = value; }

    function rescueToken(address token, uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (!IERC20(token).transfer(to, amount)) revert TokenTransferFailed();
    }

    function rescueBNB(uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }

    function _forceApprove(address token, address spender, uint256 amount) private {
        if (!IERC20(token).approve(spender, 0)) revert TokenTransferFailed();
        if (!IERC20(token).approve(spender, amount)) revert TokenTransferFailed();
    }
}
