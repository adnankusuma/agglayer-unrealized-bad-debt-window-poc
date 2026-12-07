// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {ERC20} from "@ozfull/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@ozfull/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@ozfull/contracts/utils/math/Math.sol";

/// @notice Plain mintable ERC20.
contract MockERC20 is ERC20 {
    uint8 private _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice ERC20 that takes a transfer fee (fee-on-transfer), burned.
contract FeeERC20 is ERC20 {
    uint256 public feeBps; // e.g. 100 = 1%

    constructor(uint256 feeBps_) ERC20("FeeToken", "FEE") {
        feeBps = feeBps_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && feeBps > 0) {
            uint256 fee = (value * feeBps) / 10_000;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @notice Minimal WETH9.
contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @notice Configurable ERC4626-style yield vault.
/// totalAssets = real underlying balance (yield = real transfers in; loss = real transfers out to dead).
/// Modes: depositRevertMode (0 none, 1 Error(string), 2 short custom error, 3 68-byte allowance-style),
/// convertReverts (convertToAssets reverts), reenterTarget (call back into a target during deposit/withdraw).
contract MockYieldVault is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public immutable underlying;
    uint256 public depositCap = type(uint256).max;
    uint8 public depositRevertMode;
    bool public convertReverts;
    address public reenterTarget;
    bytes public reenterCalldata;
    bool public reenterOnDeposit;
    bool public reenterOnWithdraw;
    bool public lastReenterSucceeded;

    error VaultCustomError();
    error AllowanceStyleError(address spender, uint256 allowance, uint256 needed);

    constructor(IERC20 underlying_) ERC20("Mock Yield Vault", "MYV") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return assets;
        return Math.mulDiv(assets, ts, totalAssets());
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        if (convertReverts) revert VaultCustomError();
        uint256 ts = totalSupply();
        if (ts == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), ts);
    }

    function maxDeposit(address) external view returns (uint256) {
        // MetaMorpho-style total supply cap semantics.
        uint256 ta = totalAssets();
        return depositCap > ta ? depositCap - ta : 0;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        return convertToAssets(balanceOf(owner));
    }

    function maxRedeem(address owner) external view returns (uint256) {
        return balanceOf(owner);
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return assets;
        return Math.mulDiv(assets, ts, totalAssets(), Math.Rounding.Ceil);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (depositRevertMode == 1) revert("VAULT_DEPOSIT_REVERT");
        if (depositRevertMode == 2) revert VaultCustomError();
        if (depositRevertMode == 3) revert AllowanceStyleError(msg.sender, 0, assets);
        shares = convertToShares(assets);
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
        if (reenterOnDeposit && reenterTarget != address(0)) {
            (bool ok,) = reenterTarget.call(reenterCalldata);
            lastReenterSucceeded = ok;
        }
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        uint256 ts = totalSupply();
        shares = ts == 0 ? assets : Math.mulDiv(assets, ts, totalAssets(), Math.Rounding.Ceil);
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        underlying.safeTransfer(receiver, assets);
        if (reenterOnWithdraw && reenterTarget != address(0)) {
            (bool ok,) = reenterTarget.call(reenterCalldata);
            lastReenterSucceeded = ok;
        }
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        assets = convertToAssets(shares);
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        underlying.safeTransfer(receiver, assets);
    }

    // --- test controls ---
    function setDepositCap(uint256 cap) external {
        depositCap = cap;
    }

    function setDepositRevertMode(uint8 mode) external {
        depositRevertMode = mode;
    }

    function setConvertReverts(bool v) external {
        convertReverts = v;
    }

    function setReenter(address target, bytes calldata data, bool onDeposit, bool onWithdraw) external {
        reenterTarget = target;
        reenterCalldata = data;
        reenterOnDeposit = onDeposit;
        reenterOnWithdraw = onWithdraw;
    }

    /// @notice Simulate vault loss: move underlying out (bad debt socialization).
    function realizeLoss(uint256 amount) external {
        underlying.safeTransfer(address(0xdead), amount);
    }
}

/// @notice Minimal LxLy bridge mock: pulls bridged tokens, delivers claims from its balance.
contract MockBridge {
    using SafeERC20 for IERC20;

    struct Leaf {
        uint32 destinationNetwork;
        address destinationAddress;
        uint256 amount;
        address token;
    }

    Leaf[] public leaves;
    uint32 public networkIDValue = 0;

    function networkID() external view returns (uint32) {
        return networkIDValue;
    }

    function gasTokenAddress() external pure returns (address) {
        return address(0);
    }

    function gasTokenNetwork() external pure returns (uint32) {
        return 0;
    }

    function bridgeAsset(
        uint32 destinationNetwork,
        address destinationAddress,
        uint256 amount,
        address token,
        bool,
        bytes calldata
    ) external payable {
        if (token == address(0)) {
            // native gas token path (unused in vb harness except record)
            leaves.push(Leaf(destinationNetwork, destinationAddress, msg.value, token));
        } else {
            IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
            leaves.push(Leaf(destinationNetwork, destinationAddress, amount, token));
        }
    }

    function claimAsset(
        bytes32[32] calldata,
        bytes32[32] calldata,
        uint256,
        bytes32,
        bytes32,
        uint32,
        address originTokenAddress,
        uint32,
        address destinationAddress,
        uint256 amount,
        bytes calldata
    ) external {
        IERC20(originTokenAddress).safeTransfer(destinationAddress, amount);
    }

    function claimMessage(
        bytes32[32] calldata,
        bytes32[32] calldata,
        uint256,
        bytes32,
        bytes32,
        uint32 originNetwork,
        address originAddress,
        uint32,
        address destinationAddress,
        uint256,
        bytes calldata metadata
    ) external {
        (bool ok, bytes memory ret) = destinationAddress.call(
            abi.encodeWithSignature("onMessageReceived(address,uint32,bytes)", originAddress, originNetwork, metadata)
        );
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function bridgeMessage(uint32, address, bool, bytes calldata) external payable {}

    function wrappedAddressIsNotMintable(address) external pure returns (bool) {
        return false;
    }

    function leafCount() external view returns (uint256) {
        return leaves.length;
    }
}
