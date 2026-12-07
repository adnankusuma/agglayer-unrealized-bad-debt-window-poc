// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {ERC20} from "@ozfull/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@ozfull/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@ozfull/contracts/utils/math/Math.sol";

/// @notice MetaMorpho-shaped yield vault mock for strategy-accounting tests.
///
/// Two-state accounting, mirroring Morpho market semantics:
/// - `marketFace` is the loan book at face value including accrued interest.
///   Reported totalAssets = idle cash + marketFace. Bad debt stays inside
///   marketFace until `realizeBadDebt()` (liquidation) removes it.
/// - `unrealizedBadDebt` is the face portion that is not recoverable but has
///   not been realized yet. It is invisible to every ERC-4626 view.
/// - `marketLiquidity` is the face portion withdrawable right now (repayable
///   loans). Withdrawals are capped by idle cash + marketLiquidity, like
///   MetaMorpho's liquidity-limited maxWithdraw.
/// - `pendingFee` models MetaMorpho's performance fee accrued since
///   lastTotalAssets. With `feeNetted == true`, conversions net the pending
///   fee shares (MetaMorpho's `_accruedFeeAndAssets` semantics). With
///   `feeNetted == false`, conversions ignore the pending fee until
///   `accrueFee()` mints the fee shares (naive vault semantics).
///
/// Lent cash sits in a `market` escrow address; interest accrual raises
/// marketFace without moving cash, so reported NAV can exceed cash held.
contract MetaMorphoMock is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public immutable underlying;
    address public immutable market;

    uint256 public marketFace;
    uint256 public unrealizedBadDebt;
    uint256 public marketLiquidity;
    uint256 public pendingFee;
    bool public feeNetted;
    address public feeRecipient;

    constructor(IERC20 underlying_, address market_) ERC20("MetaMorpho Mock", "MM") {
        underlying = underlying_;
        market = market_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function idleCash() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function reportedTotalAssets() public view returns (uint256) {
        return idleCash() + marketFace;
    }

    function totalAssets() external view returns (uint256) {
        return reportedTotalAssets();
    }

    /// @notice Recoverable value: what holders could actually get if the
    /// bad debt were realized and every liquid loan repaid.
    function recoverableAssets() public view returns (uint256) {
        return idleCash() + marketFace - unrealizedBadDebt;
    }

    function _feeShares() internal view returns (uint256) {
        if (pendingFee == 0 || totalSupply() == 0) return 0;
        uint256 ta = reportedTotalAssets();
        if (pendingFee >= ta) return 0;
        return Math.mulDiv(pendingFee, totalSupply(), ta - pendingFee);
    }

    function _effectiveSupply() internal view returns (uint256) {
        return totalSupply() + (feeNetted ? _feeShares() : 0);
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ts = _effectiveSupply();
        if (ts == 0) return assets;
        return Math.mulDiv(assets, ts, reportedTotalAssets());
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 ts = _effectiveSupply();
        if (ts == 0) return shares;
        return Math.mulDiv(shares, reportedTotalAssets(), ts);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxMint(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function availableLiquidity() public view returns (uint256) {
        return idleCash() + marketLiquidity;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        uint256 byShares = convertToAssets(balanceOf(owner));
        uint256 liq = availableLiquidity();
        return byShares < liq ? byShares : liq;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        uint256 sharesForLiq = convertToShares(availableLiquidity());
        uint256 bal = balanceOf(owner);
        return bal < sharesForLiq ? bal : sharesForLiq;
    }

    function previewDeposit(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) external view returns (uint256) {
        uint256 ts = _effectiveSupply();
        if (ts == 0) return shares;
        return Math.mulDiv(shares, reportedTotalAssets(), ts, Math.Rounding.Ceil);
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        uint256 ts = _effectiveSupply();
        if (ts == 0) return assets;
        return Math.mulDiv(assets, ts, reportedTotalAssets(), Math.Rounding.Ceil);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function mint(uint256 shares, address receiver) external returns (uint256 assets) {
        assets = this.previewMint(shares);
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        require(assets <= availableLiquidity(), "MM: insufficient liquidity");
        shares = this.previewWithdraw(assets);
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        _payOut(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        assets = convertToAssets(shares);
        require(assets <= availableLiquidity(), "MM: insufficient liquidity");
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        _payOut(receiver, assets);
    }

    function _payOut(address receiver, uint256 assets) internal {
        uint256 idle = idleCash();
        if (assets > idle) {
            uint256 fromMarket = assets - idle;
            marketFace -= fromMarket;
            marketLiquidity -= fromMarket;
            underlying.safeTransferFrom(market, address(this), fromMarket);
        }
        underlying.safeTransfer(receiver, assets);
    }

    // --- market controls (test only) ---

    /// @notice Lend idle cash into the market escrow; face value rises.
    function lend(uint256 amount) external {
        underlying.safeTransfer(market, amount);
        marketFace += amount;
    }

    /// @notice Accrue interest on the loan book (no cash moves).
    function accrueInterest(uint256 amount) external {
        marketFace += amount;
    }

    /// @notice Mark part of the face value as unrealized bad debt and set
    /// the currently withdrawable liquidity.
    function setBadDebt(uint256 amount, uint256 liquidity) external {
        unrealizedBadDebt = amount;
        marketLiquidity = liquidity;
    }

    function setMarketLiquidity(uint256 liquidity) external {
        marketLiquidity = liquidity;
    }

    /// @notice Liquidation realizes the bad debt: reported NAV drops to
    /// recoverable value.
    function realizeBadDebt() external {
        marketFace -= unrealizedBadDebt;
        unrealizedBadDebt = 0;
    }

    function setPendingFee(uint256 fee, bool netted, address recipient) external {
        pendingFee = fee;
        feeNetted = netted;
        feeRecipient = recipient;
    }

    /// @notice Mint the pending fee shares (MetaMorpho `_accrueFee`).
    function accrueFee() external {
        uint256 fs = _feeShares();
        pendingFee = 0;
        if (fs > 0) _mint(feeRecipient, fs);
    }
}
