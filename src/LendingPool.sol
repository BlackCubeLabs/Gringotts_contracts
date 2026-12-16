// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {InterestRateModel} from "./InterestRateModel.sol";
import {PriceOracle} from "./PriceOracle.sol";

/// @notice Local research market for native TAO collateral and a single 6-decimal token.
/// @dev Unsolicited tokens do not mint claims or influence the exchange rate. All shares are nontransferable.
contract LendingPool is ReentrancyGuard {
    using SafeERC20 for IERC20;
    /// @dev New borrowing stops at 80% LTV. Liquidation starts at 85%, the same split Aave uses between max LTV and the liquidation threshold.
    uint256 public constant MAX_LTV_BPS = 8_000;
    uint256 public constant LIQUIDATION_BPS = 8_500;
    uint256 public constant BONUS_BPS = 800;
    uint256 public constant RESERVE_BPS = 1_500;
    uint256 public constant SUPPLY_CAP = 20_000_000e6;
    uint256 public constant DEBT_CAP = 10_000_000e6;
    uint256 public constant WEI_PER_RAO = 1e9;
    uint256 private constant BPS = 10_000;
    uint256 private constant YEAR_BPS = 365 days * BPS;
    uint256 private constant SHARE_SCALE = 1e12;

    IERC20 public immutable usdc;
    PriceOracle public immutable oracle;
    address public immutable guardian;
    bool public paused;
    uint256 public totalSupplyShares;
    uint256 public totalDebtShares;
    uint256 public totalCollateral;
    uint256 public lastAccrual;
    mapping(address => uint256) public supplyShares;
    mapping(address => uint256) public debtShares;
    mapping(address => uint256) public collateralOf;
    uint256 private cash;
    uint256 private debt;
    uint256 private reserve;
    uint256 private interestCarry;
    uint256 private feeCarry;

    error InvalidConfiguration();
    error InvalidAmount();
    error Unauthorized();
    error Paused();
    error CapExceeded();
    error InsufficientLiquidity();
    error InsufficientShares();
    error UnsafePosition();
    error HealthyPosition();
    error Depeg();
    error TransferFailed();
    error Insolvent();

    event PauseChanged(bool paused);
    event Supplied(address indexed caller, address indexed receiver, uint256 assets, uint256 shares);
    event Withdrawn(address indexed owner, address indexed receiver, uint256 assets, uint256 shares);
    event CollateralDeposited(address indexed owner, uint256 amount);
    event CollateralWithdrawn(address indexed owner, uint256 amount);
    event Borrowed(address indexed borrower, uint256 assets, uint256 shares);
    event Repaid(address indexed payer, address indexed borrower, uint256 assets, uint256 shares);
    event Liquidated(address indexed liquidator, address indexed borrower, uint256 repaid, uint256 seized);
    event Loss(address indexed borrower, uint256 absorbed, uint256 socialized);
    event Accrued(uint256 interest, uint256 fee);

    constructor(address usdc_, address oracle_, address guardian_) {
        require(block.chainid == 31337, "local only");
        if (
            usdc_.code.length == 0 || oracle_.code.length == 0 || guardian_ == address(0)
                || IERC20Metadata(usdc_).decimals() != 6
        ) revert InvalidConfiguration();
        usdc = IERC20(usdc_);
        oracle = PriceOracle(oracle_);
        guardian = guardian_;
        lastAccrual = block.timestamp;
    }

    function setPaused(bool value) external nonReentrant {
        if (msg.sender != guardian) revert Unauthorized();
        paused = value;
        emit PauseChanged(value);
    }

    function supply(uint256 assets, address receiver) external nonReentrant {
        if (paused) revert Paused();
        if (assets == 0 || receiver == address(0) || receiver == address(this)) revert InvalidAmount();
        _accrue();
        uint256 net = cash + debt - reserve;
        if (net + assets > SUPPLY_CAP) revert CapExceeded();
        if (totalSupplyShares != 0 && net == 0) revert Insolvent();
        uint256 shares = totalSupplyShares == 0 ? assets * SHARE_SCALE : Math.mulDiv(assets, totalSupplyShares, net);
        if (shares == 0) revert InvalidAmount();
        supplyShares[receiver] += shares;
        totalSupplyShares += shares;
        cash += assets;
        emit Supplied(msg.sender, receiver, assets, shares);
        _receiveTokens(assets);
    }

    function withdraw(uint256 assets, address receiver) external nonReentrant {
        if (assets == 0 || receiver == address(0) || receiver == address(this)) revert InvalidAmount();
        _accrue();
        if (assets > availableLiquidity()) revert InsufficientLiquidity();
        uint256 shares = Math.mulDiv(assets, totalSupplyShares, cash + debt - reserve, Math.Rounding.Ceil);
        if (shares == 0 || supplyShares[msg.sender] < shares) revert InsufficientShares();
        supplyShares[msg.sender] -= shares;
        totalSupplyShares -= shares;
        cash -= assets;
        emit Withdrawn(msg.sender, receiver, assets, shares);
        usdc.safeTransfer(receiver, assets);
    }

    function depositCollateral(uint256 amount) external payable nonReentrant {
        if (msg.value != amount || amount == 0 || amount % WEI_PER_RAO != 0) revert InvalidAmount();
        collateralOf[msg.sender] += amount;
        totalCollateral += amount;
        emit CollateralDeposited(msg.sender, amount);
    }

    function withdrawCollateral(uint256 amount) external nonReentrant {
        if (amount == 0 || amount % WEI_PER_RAO != 0 || amount > collateralOf[msg.sender]) revert InvalidAmount();
        _accrue();
        collateralOf[msg.sender] -= amount;
        totalCollateral -= amount;
        if (debtShares[msg.sender] != 0) _checkLimit(msg.sender);
        emit CollateralWithdrawn(msg.sender, amount);
        _sendNative(msg.sender, amount);
    }

    function borrow(uint256 amount) external nonReentrant {
        if (paused) revert Paused();
        if (amount == 0) revert InvalidAmount();
        _accrue();
        if (debt + amount > DEBT_CAP) revert CapExceeded();
        if (amount > availableLiquidity()) revert InsufficientLiquidity();
        uint256 shares =
            debt == 0 ? amount * SHARE_SCALE : Math.mulDiv(amount, totalDebtShares, debt, Math.Rounding.Ceil);
        totalDebtShares += shares;
        debtShares[msg.sender] += shares;
        debt += amount;
        cash -= amount;
        _checkLimit(msg.sender);
        emit Borrowed(msg.sender, amount, shares);
        usdc.safeTransfer(msg.sender, amount);
    }

    /// @notice Pass type(uint256).max to clear all accrued debt.
    function repay(uint256 amount) external nonReentrant returns (uint256 paid) {
        _accrue();
        paid = Math.min(amount, debtOf(msg.sender));
        if (paid == 0) revert InvalidAmount();
        _repay(msg.sender, paid);
        _receiveTokens(paid);
    }

    /// @notice Independent of the subnet. Maximum payment is capped at recoverable collateral less the bonus.
    function liquidate(address borrower, uint256 repayAmount)
        external
        nonReentrant
        returns (uint256 paid, uint256 seized)
    {
        if (repayAmount == 0) revert InvalidAmount();
        _accrue();
        (uint256 tao, uint256 stable) = oracle.prices();
        uint256 collateral = collateralOf[borrower];
        uint256 owed = debtOf(borrower);
        uint256 value = _value(collateral, tao, stable);
        if (owed * BPS <= value * LIQUIDATION_BPS) revert HealthyPosition();
        uint256 recoverable = value * BPS / (BPS + BONUS_BPS);
        paid = Math.min(Math.min(repayAmount, owed), recoverable);
        if (paid == recoverable) {
            seized = collateral;
        } else {
            // One atomic USDC unit converts to 1000 rao at a 1:1 price ratio.
            uint256 rao = Math.mulDiv(paid * (BPS + BONUS_BPS), stable * 1000, tao * BPS);
            seized = rao * WEI_PER_RAO;
        }
        if (seized == 0) revert InvalidAmount();
        collateralOf[borrower] -= seized;
        totalCollateral -= seized;
        if (paid != 0) _repay(borrower, paid);
        if (collateralOf[borrower] == 0 && debtShares[borrower] > 0) _writeOff(borrower);
        emit Liquidated(msg.sender, borrower, paid, seized);
        if (paid != 0) _receiveTokens(paid);
        _sendNative(msg.sender, seized);
    }

    function accrue() external nonReentrant {
        _accrue();
    }

    function totalDebtAssets() public view returns (uint256) {
        (uint256 interest,) = _pending();
        return debt + interest;
    }

    function reserves() public view returns (uint256) {
        (, uint256 fee) = _pending();
        return reserve + fee;
    }

    function totalSupplyAssets() public view returns (uint256) {
        (uint256 interest, uint256 fee) = _pending();
        return cash + debt + interest - reserve - fee;
    }

    function availableLiquidity() public view returns (uint256) {
        return cash - Math.min(cash, reserves());
    }

    function supplyOf(address lender) public view returns (uint256) {
        return totalSupplyShares == 0 ? 0 : Math.mulDiv(supplyShares[lender], totalSupplyAssets(), totalSupplyShares);
    }

    function debtOf(address borrower) public view returns (uint256) {
        return totalDebtShares == 0
            ? 0
            : Math.mulDiv(debtShares[borrower], totalDebtAssets(), totalDebtShares, Math.Rounding.Ceil);
    }

    function getHealthFactor(address borrower) external view returns (uint256) {
        uint256 owed = debtOf(borrower);
        if (owed == 0) return type(uint256).max;
        (uint256 tao, uint256 stable) = oracle.prices();
        return Math.mulDiv(_value(collateralOf[borrower], tao, stable), LIQUIDATION_BPS * 1e14, owed);
    }

    function utilizationBps() public view returns (uint256) {
        return _util(totalDebtAssets(), totalSupplyAssets());
    }

    function borrowAprBps() public view returns (uint256) {
        return InterestRateModel.borrowRate(utilizationBps());
    }

    function supplyAprBps() external view returns (uint256) {
        return borrowAprBps() * utilizationBps() * (BPS - RESERVE_BPS) / (BPS * BPS);
    }

    function _util(uint256 borrowed, uint256 supplied) private pure returns (uint256) {
        if (borrowed == 0) return 0;
        return borrowed >= supplied ? BPS : borrowed * BPS / supplied;
    }

    function _value(uint256 collateral, uint256 tao, uint256 stable) private pure returns (uint256) {
        return Math.mulDiv(collateral, tao, stable * 1e12);
    }

    function _checkLimit(address borrower) private view {
        (uint256 tao, uint256 stable) = oracle.prices();
        if (stable < 980_000 || stable > 1_020_000) revert Depeg();
        uint256 value = _value(collateralOf[borrower], tao, stable);
        if (debtOf(borrower) * BPS > value * MAX_LTV_BPS) revert UnsafePosition();
    }

    function _repay(address borrower, uint256 paid) private {
        bool full = paid == debtOf(borrower);
        uint256 shares = full ? debtShares[borrower] : Math.mulDiv(paid, totalDebtShares, debt);
        if (shares == 0) revert InvalidAmount();
        // Full settlements round the payer's last micro-unit up. Excess is isolated in reserves.
        uint256 reduction = full ? Math.mulDiv(shares, debt, totalDebtShares) : paid;
        debtShares[borrower] -= shares;
        totalDebtShares -= shares;
        debt -= reduction;
        reserve += paid - reduction;
        cash += paid;
        if (totalDebtShares == 0) interestCarry = 0;
        emit Repaid(msg.sender, borrower, paid, shares);
    }

    function _writeOff(address borrower) private {
        uint256 shares = debtShares[borrower];
        uint256 loss = Math.mulDiv(shares, debt, totalDebtShares);
        uint256 absorbed = Math.min(reserve, loss);
        reserve -= absorbed;
        debt -= loss;
        totalDebtShares -= shares;
        delete debtShares[borrower];
        if (totalDebtShares == 0) interestCarry = 0;
        emit Loss(borrower, absorbed, loss - absorbed);
    }

    function _interestNumerator() private view returns (uint256) {
        uint256 rate = InterestRateModel.borrowRate(_util(debt, cash + debt - reserve));
        return debt * rate * (block.timestamp - lastAccrual) + interestCarry;
    }

    function _pending() private view returns (uint256 interest, uint256 fee) {
        interest = _interestNumerator() / YEAR_BPS;
        fee = (interest * RESERVE_BPS + feeCarry) / BPS;
    }

    function _accrue() private {
        if (lastAccrual == block.timestamp) return;
        uint256 numerator = _interestNumerator();
        uint256 interest = numerator / YEAR_BPS;
        interestCarry = numerator % YEAR_BPS;
        uint256 fees = interest * RESERVE_BPS + feeCarry;
        uint256 fee = fees / BPS;
        feeCarry = fees % BPS;
        lastAccrual = block.timestamp;
        debt += interest;
        reserve += fee;
        if (interest != 0) emit Accrued(interest, fee);
    }

    function _receiveTokens(uint256 assets) private {
        uint256 beforeBalance = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), assets);
        if (usdc.balanceOf(address(this)) != beforeBalance + assets) revert TransferFailed();
    }

    function _sendNative(address to, uint256 amount) private {
        (bool success,) = payable(to).call{value: amount}("");
        if (!success) revert TransferFailed();
    }
}
