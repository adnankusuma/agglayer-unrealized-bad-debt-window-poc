// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test, console2} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@ozfull/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";

import {VaultBridgeToken} from "../../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";
import {VaultBridgeTokenInitializer} from "../../src/VaultBridgeTokenInitializer.sol";
import {GenericVaultBridgeToken} from "../../src/vault-bridge-tokens/GenericVaultBridgeToken.sol";
import {MigrationManager} from "../../src/MigrationManager.sol";

import {MockERC20, MockBridge} from "../pass3/Mocks.sol";
import {MetaMorphoMock} from "./MetaMorphoMock.sol";

/// @notice Strategy-accounting application test (topic 36): VaultBridgeToken
/// over a MetaMorpho-shaped yield vault with two-state (reported vs
/// recoverable) accounting. Cells Y1-Y7 from the yield_strategy_accounting_audit
/// skill: unrealized bad-debt windows, harvest/collect timing, loss
/// socialization, donation bailouts, migration, fee-accrual timing.
abstract contract StrategyBase is Test {
    address internal admin = makeAddr("admin");
    address internal proxyAdminOwner = makeAddr("proxyAdminOwner");
    address internal yieldRecipient = makeAddr("yieldRecipient");
    address internal collector = makeAddr("collector");
    address internal rebalancer = makeAddr("rebalancer");
    address internal market = makeAddr("market");
    address internal feeRecipient = makeAddr("feeRecipient");

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    uint256 internal constant U = 1e6; // underlying has 6 decimals
    uint256 internal constant SLIPPAGE = 0.01e18; // production: 1%

    MockERC20 internal underlying;
    MetaMorphoMock internal mmVault;
    MockBridge internal bridge;

    VaultBridgeTokenPart2 internal part2;
    VaultBridgeTokenInitializer internal initializer;
    GenericVaultBridgeToken internal vb;
    MigrationManager internal mm;

    function _deploy() internal {
        underlying = new MockERC20("Mock USD", "MUSD", 6);
        mmVault = new MetaMorphoMock(IERC20(address(underlying)), market);
        bridge = new MockBridge();

        vm.prank(market);
        underlying.approve(address(mmVault), type(uint256).max);

        part2 = new VaultBridgeTokenPart2();
        initializer = new VaultBridgeTokenInitializer();

        MigrationManager mmImpl = new MigrationManager();
        TransparentUpgradeableProxy mmProxy = new TransparentUpgradeableProxy(
            address(mmImpl), proxyAdminOwner, abi.encodeCall(MigrationManager.initialize, (admin, address(bridge)))
        );
        mm = MigrationManager(payable(address(mmProxy)));

        GenericVaultBridgeToken vbImpl = new GenericVaultBridgeToken();
        VaultBridgeToken.InitializationParameters memory p = VaultBridgeToken.InitializationParameters({
            owner: admin,
            name: "Vault Bridge Mock USD",
            symbol: "vbMUSD",
            underlyingToken: address(underlying),
            minimumReservePercentage: 0,
            yieldVault: address(mmVault),
            yieldRecipient: yieldRecipient,
            lxlyBridge: address(bridge),
            minimumYieldVaultDeposit: 0,
            migrationManager: address(mm),
            yieldVaultMaximumSlippagePercentage: SLIPPAGE,
            vaultBridgeTokenPart2: address(part2)
        });
        TransparentUpgradeableProxy vbProxy = new TransparentUpgradeableProxy(
            address(vbImpl),
            proxyAdminOwner,
            abi.encodeCall(GenericVaultBridgeToken.initialize, (address(initializer), p))
        );
        vb = GenericVaultBridgeToken(payable(address(vbProxy)));

        vm.startPrank(admin);
        vb.grantRole(vb.YIELD_COLLECTOR_ROLE(), collector);
        vb.grantRole(vb.REBALANCER_ROLE(), rebalancer);
        vm.stopPrank();
    }

    function _fund(address user, uint256 amount) internal {
        underlying.mint(user, amount);
        vm.prank(user);
        underlying.approve(address(vb), type(uint256).max);
    }

    function _p2() internal view returns (VaultBridgeTokenPart2) {
        return VaultBridgeTokenPart2(payable(address(vb)));
    }

    /// @notice Call target with data, assert it reverts with the given
    /// error selector (prefix match; forge's bytes4 expectRevert is exact).
    function _expectRevertSel(bytes4 sel, address target, bytes memory data) internal {
        (bool ok, bytes memory ret) = target.call(data);
        assertFalse(ok, "expected revert");
        assertTrue(ret.length >= 4, "revert data too short");
        bytes4 got;
        assembly {
            got := mload(add(ret, 32))
        }
        assertEq(got, sel, "wrong revert selector");
    }

    function _deposit(address user, uint256 amount) internal {
        vm.prank(user);
        vb.deposit(amount, user);
    }

    /// @notice Two holders deposit 5M each; vault lends 9M, accrues 100k
    /// interest. State: supply 10M, reported 10.1M, recoverable 10.1M.
    function _setupHealthy() internal {
        _deploy();
        _fund(alice, 5_000_000 * U);
        _fund(bob, 5_000_000 * U);
        _fund(carol, 2_000_000 * U);
        _deposit(alice, 5_000_000 * U);
        _deposit(bob, 5_000_000 * U);
        mmVault.lend(9_000_000 * U);
        underlying.mint(market, 2_000_000 * U); // borrower cash backing interest payouts
        mmVault.accrueInterest(100_000 * U);
        mmVault.setMarketLiquidity(9_100_000 * U);
    }

    /// @notice Healthy setup + 500k unrealized bad debt. Reported 10.1M,
    /// recoverable 9.6M. `liquidity` = withdrawable market face portion.
    function _setupWindow(uint256 liquidity) internal {
        _setupHealthy();
        mmVault.setBadDebt(500_000 * U, liquidity);
    }
}

contract StrategyPassTest is StrategyBase {
    // ---------------------------------------------------------------
    // Y1b: unrealized bad-debt window, high liquidity.
    // Views read whole, gate passes, collect + exit at par, then
    // realization freezes the tail. Full gap lands on bob.
    // ---------------------------------------------------------------
    function test_Y1b_window_gateDefeated_fullGapToTail() public {
        _setupWindow(8_600_000 * U);

        // Window state: reported 10.1M, recoverable 9.6M, gap 500k.
        assertEq(mmVault.reportedTotalAssets(), 10_100_000 * U);
        assertEq(mmVault.recoverableAssets(), 9_600_000 * U);

        // Every vbToken view reads whole: surplus, not deficit.
        assertEq(vb.stakedAssets(), 10_100_000 * U);
        (bool positive, uint256 diff) = vb.backingDifference();
        assertTrue(positive);
        assertEq(diff, 100_000 * U);
        assertEq(vb.yield(), 100_000 * U);
        assertEq(vb.maxWithdraw(alice), 5_000_000 * U);

        // Collector mints the phantom interest (100k incl. interest on
        // the insolvent loan) to the recipient.
        vm.prank(collector);
        _p2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U);

        // Recipient and alice exit at par during the window. The
        // solvency gate passes: it reads the same reported NAV.
        vm.prank(yieldRecipient);
        vb.withdraw(100_000 * U, yieldRecipient, yieldRecipient);
        assertEq(underlying.balanceOf(yieldRecipient), 100_000 * U);

        vm.prank(alice);
        vb.withdraw(5_000_000 * U, alice, alice);
        assertEq(underlying.balanceOf(alice), 5_000_000 * U);

        // Liquidation realizes the bad debt.
        mmVault.realizeBadDebt();
        assertEq(vb.stakedAssets(), 4_500_000 * U);
        (positive, diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 500_000 * U);

        // Bob is frozen by the gate even though the vault still holds
        // 4.5M of liquidity: the gate now reads the realized rate.
        assertEq(mmVault.availableLiquidity(), 4_500_000 * U);
        vm.prank(bob);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, bob, bob))
        );

        // Bob's claim: 5M par vs 4.5M recoverable. Pro-rata control
        // loss would be 200k; bob bears the full 500k gap.
        console2.log("Y1b bob par claim:", vb.balanceOf(bob) / U);
        console2.log("Y1b backing left for bob:", vb.stakedAssets() / U);
        console2.log("Y1b alice extracted at par:", underlying.balanceOf(alice) / U);
        console2.log("Y1b recipient extracted:", underlying.balanceOf(yieldRecipient) / U);
    }

    // ---------------------------------------------------------------
    // Y1a: same window, liquidity capped at 3M total. Exits drain
    // liquidity at par; tail freeze is liquidity + gate combined.
    // ---------------------------------------------------------------
    function test_Y1a_window_liquidityCapped() public {
        _setupWindow(2_000_000 * U);

        assertEq(vb.maxWithdraw(alice), 3_000_000 * U);

        vm.prank(collector);
        _p2().collectYield();
        vm.prank(yieldRecipient);
        vb.withdraw(100_000 * U, yieldRecipient, yieldRecipient);
        vm.prank(alice);
        vb.withdraw(2_900_000 * U, alice, alice);

        // Liquidity exhausted: next exit reverts.
        vm.prank(alice);
        _expectRevertSel(
            VaultBridgeToken.AssetsTooLarge.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1 * U, alice, alice))
        );

        mmVault.realizeBadDebt();
        // Supply 7.1M (alice 2.1M + bob 5M), backing 6.6M, deficit 500k.
        assertEq(vb.totalSupply(), 7_100_000 * U);
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 500_000 * U);

        // Bob pro-rata claim: 5M * 6.6/7.1 = 4,647,887. Loss 352,113
        // vs 200k pro-rata control. Alice total: 2.9M out + claim
        // 2.1M*6.6/7.1 = 1,952,113 -> 4,852,113 (+52,113 vs control).
        uint256 bobClaim = (vb.balanceOf(bob) * vb.stakedAssets()) / vb.totalSupply();
        uint256 aliceClaim = (vb.balanceOf(alice) * vb.stakedAssets()) / vb.totalSupply();
        console2.log("Y1a bob claim:", bobClaim / U);
        console2.log("Y1a alice total:", (underlying.balanceOf(alice) + aliceClaim) / U);
        assertEq(bobClaim, 4_647_887_323_943); // 5M*6.6/7.1 in raw units (floor)
    }

    // ---------------------------------------------------------------
    // Y1 control: deficit realized first (visible). The gate works:
    // no par exits, no yield to collect. This is the T2/T5 shape
    // Pass 7 killed; the window above is the delta.
    // ---------------------------------------------------------------
    function test_Y1control_visibleDeficit_gateFreezes() public {
        _setupWindow(8_600_000 * U);
        mmVault.realizeBadDebt();

        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 400_000 * U);
        assertEq(vb.yield(), 0);

        vm.prank(collector);
        vm.expectRevert(VaultBridgeToken.NoYield.selector);
        _p2().collectYield();

        // Gate freezes par exits despite 9.6M liquidity available.
        vm.prank(alice);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, alice, alice))
        );
    }

    // ---------------------------------------------------------------
    // Y1c: deposit during the window. Carol buys in at par while
    // views show a surplus; realization transfers 36,364 of her
    // deposit to incumbents. Deposit-side solvency check passes.
    // ---------------------------------------------------------------
    function test_Y1c_depositDuringWindow() public {
        _setupWindow(8_600_000 * U);

        (bool positive, uint256 diff) = vb.backingDifference();
        assertTrue(positive); // carol sees a surplus, not a deficit
        assertEq(diff, 100_000 * U);

        _deposit(carol, 1_000_000 * U);
        assertEq(vb.balanceOf(carol), 1_000_000 * U);

        mmVault.realizeBadDebt();
        (positive, diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 400_000 * U);

        // Carol claim: 1M * 10.6/11 = 963,636. Loss 36,364 to
        // incumbents (their claims rise from 9.6M to 9,636,364).
        uint256 carolClaim = (vb.balanceOf(carol) * vb.stakedAssets()) / vb.totalSupply();
        console2.log("Y1c carol claim:", carolClaim / U);
        assertEq(carolClaim, 963_636_363_636);

        vm.prank(carol);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, carol, carol))
        );
    }

    // ---------------------------------------------------------------
    // Y1d: mint-only crystallization. Recipient collects but does
    // NOT exit; the mint alone transfers value from holders to the
    // recipient (claims on phantom interest).
    // ---------------------------------------------------------------
    function test_Y1d_mintOnlyTransfer() public {
        _setupWindow(8_600_000 * U);

        vm.prank(collector);
        _p2().collectYield();
        mmVault.realizeBadDebt();

        // Supply 10.1M, backing 9.6M. Recipient claim 95,049;
        // alice/bob claims 4,752,475 each (loss 247,525 vs 200k
        // control). The mint transferred 95,049 from holders.
        uint256 recipClaim = (vb.balanceOf(yieldRecipient) * vb.stakedAssets()) / vb.totalSupply();
        uint256 aliceClaim = (vb.balanceOf(alice) * vb.stakedAssets()) / vb.totalSupply();
        console2.log("Y1d recipient claim:", recipClaim / U);
        console2.log("Y1d alice claim:", aliceClaim / U);
        assertEq(recipClaim, 95_049_504_950);
        assertEq(aliceClaim, 4_752_475_247_524);
    }

    // ---------------------------------------------------------------
    // Y1e: small bad debt (50k < 100k interest). Gate tolerance
    // (1% of staked) delays the freeze but does not bound the
    // transfer: par exits proceed until staked falls to 5M, then
    // the tail freezes bearing the full 50k.
    // ---------------------------------------------------------------
    function test_Y1e_smallBadDebt_transferUnboundedByGate() public {
        _setupHealthy();
        mmVault.setBadDebt(50_000 * U, 9_050_000 * U);

        vm.prank(collector);
        _p2().collectYield();
        vm.prank(yieldRecipient);
        vb.withdraw(100_000 * U, yieldRecipient, yieldRecipient);
        mmVault.realizeBadDebt();

        // Deficit 50k, staked 9.95M: gate passes (50k <= 99.5k).
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 50_000 * U);

        // Alice exits 4.95M at par; staked falls to 5M.
        vm.prank(alice);
        vb.withdraw(4_950_000 * U, alice, alice);
        assertEq(underlying.balanceOf(alice), 4_950_000 * U);

        // Next par exit freezes: deficit 50k > 1% of remaining 5M
        // staked once staked drops below 5M.
        vm.prank(bob);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector,
            address(vb),
            abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, bob, bob))
        );

        // Bob + alice remainder: claims 5.05M vs backing 5M.
        // Transfer vs control: recipient +100k, alice avoided
        // 24,750 of loss on exited portion; tail bears 50k.
        console2.log("Y1e staked at freeze:", vb.stakedAssets() / U);
        console2.log("Y1e supply at freeze:", vb.totalSupply() / U);
    }

    // ---------------------------------------------------------------
    // Y2: repeat collect. Identity conversions: no rounding drift,
    // second collect reverts, dust accrual collects exactly.
    // ---------------------------------------------------------------
    function test_Y2_repeatCollect_noDrift() public {
        _setupHealthy();

        vm.prank(collector);
        _p2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U);
        assertEq(vb.yield(), 0);

        vm.prank(collector);
        vm.expectRevert(VaultBridgeToken.NoYield.selector);
        _p2().collectYield();

        // Dust accrual of 3 raw units collects exactly 3.
        mmVault.accrueInterest(3);
        assertEq(vb.yield(), 3);
        vm.prank(collector);
        _p2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U + 3);
        assertEq(vb.yield(), 0);
    }

    // ---------------------------------------------------------------
    // Y3: donation bailout / gate-flip. Realized deficit 400k.
    // Gate boundary at D = 304,000 (deficit <= staked * 1%).
    // Donor exits whole but nets less than pro-rata: donor-negative.
    // ---------------------------------------------------------------
    function test_Y3_donateGateFlip_donorNegative() public {
        _setupWindow(8_600_000 * U);
        mmVault.realizeBadDebt();

        // Below boundary: gate still freezes bob.
        _fund(bob, 400_000 * U);
        vm.prank(bob);
        _p2().donateAsYield(303_999 * U);
        vm.prank(bob);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (5_000_000 * U, bob, bob))
        );

        // At boundary (total donated 304,000): gate passes.
        vm.prank(bob);
        _p2().donateAsYield(1 * U);
        vm.prank(bob);
        vb.withdraw(5_000_000 * U, bob, bob);

        // Bob: received 5M, donated 304k -> net loss 304k vs 200k
        // pro-rata control. Alice left with 4,904,000 backing
        // (loss 96k). Donation subsidizes the tail; no extraction.
        assertEq(underlying.balanceOf(bob), 5_000_000 * U + 96_000 * U);
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 96_000 * U);
        console2.log("Y3 bob net loss vs par:", uint256(304_000));
        console2.log("Y3 alice remaining deficit:", diff / U);
    }

    // ---------------------------------------------------------------
    // Y4: migration with uncollected yield. setYieldVault strands
    // the old position; fresh deposits trap; recovery needs the
    // slippage parameter raised or a donation (drain checks block
    // single-vault recovery). Admin-trust shape, numbers recorded.
    // ---------------------------------------------------------------
    function test_Y4_migration_uncollectedYield() public {
        _setupHealthy();
        assertEq(vb.yield(), 100_000 * U);

        MetaMorphoMock newVault = new MetaMorphoMock(IERC20(address(underlying)), market);
        vm.prank(market);
        underlying.approve(address(newVault), type(uint256).max);

        vm.prank(admin);
        _p2().setYieldVault(address(newVault));

        // Old position stranded: views read a 10M deficit, yield
        // uncollectible, exits frozen.
        assertEq(vb.stakedAssets(), 0);
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 10_000_000 * U);
        vm.prank(collector);
        vm.expectRevert(VaultBridgeToken.NoYield.selector);
        _p2().collectYield();
        vm.prank(alice);
        _expectRevertSel(
            VaultBridgeToken.AssetsTooLarge.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, alice, alice))
        );

        // Fresh deposit succeeds into the new vault but traps:
        // the gate reads total supply (11M) against the new
        // vault's 1M of shares.
        _deposit(carol, 1_000_000 * U);
        assertEq(vb.balanceOf(carol), 1_000_000 * U);
        vm.prank(carol);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeToken.withdraw, (1_000_000 * U, carol, carol))
        );

        // Drain-based recovery is blocked: drain's solvency check
        // reads single-vault staked against total supply.
        vm.prank(admin);
        _expectRevertSel(
            VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, address(vb), abi.encodeCall(VaultBridgeTokenPart2.drainYieldVault, (type(uint256).max, true))
        );

        // Recovery: raise slippage to 100%, drain new vault, swap
        // back, drain old vault, restore slippage. Everyone whole.
        vm.startPrank(admin);
        _p2().setYieldVaultMaximumSlippagePercentage(1e18);
        _p2().drainYieldVault(type(uint256).max, true);
        _p2().setYieldVault(address(mmVault));
        _p2().drainYieldVault(type(uint256).max, true);
        _p2().setYieldVaultMaximumSlippagePercentage(SLIPPAGE);
        vm.stopPrank();

        (positive, diff) = vb.backingDifference();
        assertTrue(positive);
        assertEq(diff, 100_000 * U);
        vm.prank(collector);
        _p2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U);
        vm.prank(carol);
        vb.withdraw(1_000_000 * U, carol, carol);
        assertEq(underlying.balanceOf(carol), 2_000_000 * U);
        console2.log("Y4 recovery admin actions: 5 (slippage up, drain, set, drain, slippage down)");
    }

    // ---------------------------------------------------------------
    // Y5a: fee timing, faithful MetaMorpho semantics (conversions
    // net pending fee shares). collectYield is exact; no deficit.
    // ---------------------------------------------------------------
    function test_Y5a_feeTiming_faithful() public {
        _setupHealthy();
        mmVault.setPendingFee(10_000 * U, true, feeRecipient);

        // Post-fee NAV: fee shares are worth exactly the pending fee,
        // so yield reads 90,000 net of the 10,000 pending fee.
        assertEq(vb.yield(), 90_000 * U);
        vm.prank(collector);
        _p2().collectYield();
        uint256 collected = vb.balanceOf(yieldRecipient);

        mmVault.accrueFee();
        (bool positive, uint256 diff) = vb.backingDifference();
        assertTrue(positive);
        assertEq(diff, 0);

        vm.prank(yieldRecipient);
        vb.withdraw(collected, yieldRecipient, yieldRecipient);
        (positive, diff) = vb.backingDifference();
        assertTrue(positive);
        assertTrue(diff <= 1); // exact up to 1 raw unit of rounding
        console2.log("Y5a collected (net of fee):", collected / U);
    }

    // ---------------------------------------------------------------
    // Y5b: fee timing, naive semantics (conversions ignore the
    // pending fee). collect-before-accrual over-mints by the
    // pending fee; holders bear 9,991 after accrual. Prices the
    // reliance on MetaMorpho's fee netting.
    // ---------------------------------------------------------------
    function test_Y5b_feeTiming_naive() public {
        _setupHealthy();
        mmVault.setPendingFee(10_000 * U, false, feeRecipient);

        assertEq(vb.yield(), 100_000 * U);
        vm.prank(collector);
        _p2().collectYield();
        vm.prank(yieldRecipient);
        vb.withdraw(100_000 * U, yieldRecipient, yieldRecipient);

        mmVault.accrueFee();
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        console2.log("Y5b deficit after accrual (raw):", diff);
        // Over-mint = the full pending fee (vb is the sole holder).
        assertEq(diff, 10_000 * U);
    }

    // ---------------------------------------------------------------
    // Y7: drain with uncollected yield. Drain moves staked to
    // reserve; backingDifference and yield() are invariant.
    // ---------------------------------------------------------------
    function test_Y7_drainWithUncollectedYield() public {
        _setupHealthy();
        assertEq(vb.yield(), 100_000 * U);

        vm.prank(admin);
        _p2().drainYieldVault(type(uint256).max, false);

        (bool positive, uint256 diff) = vb.backingDifference();
        assertTrue(positive);
        assertEq(diff, 100_000 * U);
        assertEq(vb.yield(), 100_000 * U);

        vm.prank(collector);
        _p2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U);
    }
}
