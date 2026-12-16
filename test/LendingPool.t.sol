// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MarketBase, LendingPool, PriceOracle, MockUSDC} from "./MarketBase.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract WrongPrecision is ERC20 {
    constructor() ERC20("Wrong", "WRNG") {}
}

contract CallbackReceiver {
    LendingPool internal immutable pool;
    bool public blocked;
    bool public reject;

    constructor(LendingPool pool_) {
        pool = pool_;
    }

    function deposit() external payable {
        pool.depositCollateral{value: msg.value}(msg.value);
    }

    function withdraw(bool shouldReject) external {
        reject = shouldReject;
        pool.withdrawCollateral(1 ether);
    }

    receive() external payable {
        require(!reject);
        try pool.withdrawCollateral(1 ether) {
            blocked = false;
        } catch {
            blocked = true;
        }
    }
}

contract MarketTest is MarketBase {
    function testDemoPositionAndFullClose() public {
        _position(alice, 100 ether, 4_500e6);
        assert(pool.debtOf(alice) == 4_500e6);
        assert(pool.getHealthFactor(alice) == 2_833_333_333_333_333_333);
        assert(pool.availableLiquidity() == 95_500e6);
        vm.startPrank(alice);
        pool.repay(1_000e6);
        assert(pool.repay(type(uint256).max) == 3_500e6);
        pool.withdrawCollateral(100 ether);
        vm.stopPrank();
        assert(pool.getHealthFactor(alice) == type(uint256).max);
        assert(pool.totalDebtAssets() == 0 && pool.totalDebtShares() == 0);
        assert(alice.balance == 500_000 ether);
        vm.prank(lender);
        pool.withdraw(100_000e6, lender);
        assert(pool.totalSupplyAssets() == 0 && usdc.balanceOf(address(pool)) == 0);
        assert(pool.totalSupplyShares() == 0);
    }

    function testLoanAtExactLimitAndUnauthorizedExits() public {
        _position(alice, 800 ether, 96_000e6);
        assert(pool.getHealthFactor(alice) == 1.0625e18);
        vm.startPrank(alice);
        vm.expectRevert(LendingPool.UnsafePosition.selector);
        pool.borrow(1);
        vm.expectRevert(LendingPool.UnsafePosition.selector);
        pool.withdrawCollateral(1e9);
        vm.expectRevert(LendingPool.InsufficientShares.selector);
        pool.withdraw(1, alice);
        vm.stopPrank();
        vm.startPrank(bob);
        vm.expectRevert(LendingPool.InvalidAmount.selector);
        pool.withdrawCollateral(1 ether);
        vm.expectRevert(LendingPool.Unauthorized.selector);
        pool.setPaused(true);
        vm.stopPrank();
        assert(pool.collateralOf(alice) == 800 ether);
    }

    function testPrecisionChecksAndLocalOnly() public {
        WrongPrecision wrong = new WrongPrecision();
        vm.expectRevert(LendingPool.InvalidConfiguration.selector);
        new LendingPool(address(wrong), address(oracle), address(this));
        vm.startPrank(alice);
        vm.expectRevert(LendingPool.InvalidAmount.selector);
        pool.depositCollateral{value: 1}(1);
        vm.expectRevert(LendingPool.InvalidAmount.selector);
        pool.depositCollateral{value: 1 ether}(2 ether);
        vm.stopPrank();
        vm.chainId(1);
        vm.expectRevert(bytes("local only"));
        new MockUSDC();
        vm.expectRevert(bytes("local only"));
        new LendingPool(address(usdc), address(oracle), address(this));
        vm.expectRevert(bytes("local only"));
        new PriceOracle(publishers);
    }

    function testRatesAndOneYearAccrual() public {
        _position(alice, 2_000 ether, 70_000e6);
        assert(pool.borrowAprBps() == 900 && pool.supplyAprBps() == 535);
        assert(pool.utilizationBps() == 7000);
        vm.warp(block.timestamp + 365 days);
        assert(pool.debtOf(alice) == 76_300e6);
        assert(pool.supplyOf(lender) == 105_355e6);
        assert(pool.reserves() == 945e6);
        assert(pool.availableLiquidity() == 29_055e6);
        pool.accrue();
        pool.accrue();
        assert(pool.totalSupplyAssets() == 105_355e6);
        vm.prank(alice);
        pool.repay(type(uint256).max);
        vm.prank(lender);
        pool.withdraw(105_355e6, lender);
        assert(usdc.balanceOf(address(pool)) == 945e6 && pool.availableLiquidity() == 0);
    }

    function testRateKinkAndCaps() public {
        _position(alice, 400_000 ether, 90_000e6);
        assert(pool.borrowAprBps() == 3_000 && pool.supplyAprBps() == 2295);
        vm.prank(alice);
        vm.expectRevert(LendingPool.InsufficientLiquidity.selector);
        pool.borrow(10_001e6);
        vm.prank(lender);
        pool.supply(19_900_000e6, lender);
        vm.prank(lender);
        vm.expectRevert(LendingPool.CapExceeded.selector);
        pool.supply(1, lender);
        vm.prank(alice);
        vm.expectRevert(LendingPool.CapExceeded.selector);
        pool.borrow(9_910_000e6 + 1);
    }

    function testTimeRemainderKeptAcrossAccruals() public {
        _position(alice, 1 ether, 1e6);
        for (uint256 i; i < 100; ++i) {
            vm.warp(vm.getBlockTimestamp() + 600);
            pool.accrue();
        }
        assert(pool.totalDebtAssets() == 1_000_038);
        assert(pool.reserves() == 5);
    }

    function testNoPriceNeededToReduceRisk() public {
        _position(alice, 100 ether, 4_500e6);
        vm.warp(block.timestamp + 3_601);
        vm.expectRevert(PriceOracle.NoQuorum.selector);
        pool.getHealthFactor(alice);
        vm.startPrank(alice);
        vm.expectRevert(PriceOracle.NoQuorum.selector);
        pool.borrow(1);
        vm.expectRevert(PriceOracle.NoQuorum.selector);
        pool.withdrawCollateral(1 ether);
        pool.depositCollateral{value: 1 ether}(1 ether);
        pool.repay(type(uint256).max);
        pool.withdrawCollateral(101 ether);
        vm.stopPrank();
        assert(pool.totalCollateral() == 0);
    }

    function testOracleQuorumDisagreementAndExpiry() public {
        vm.prank(alice);
        vm.expectRevert(PriceOracle.Unauthorized.selector);
        oracle.report(999e6, 1e6);
        vm.prank(publishers[0]);
        vm.expectRevert(PriceOracle.InvalidPrice.selector);
        oracle.report(0, 1e6);
        vm.prank(publishers[0]);
        oracle.report(999e6, 1e6);
        (uint256 tao,) = oracle.prices();
        assert(tao == 150e6);
        vm.prank(publishers[1]);
        oracle.report(90e6, 1e6);
        vm.expectRevert(PriceOracle.NoQuorum.selector);
        oracle.prices();
        vm.warp(block.timestamp + 3601);
        vm.prank(publishers[2]);
        oracle.report(151e6, 999_000);
        vm.expectRevert(PriceOracle.NoQuorum.selector);
        oracle.prices();
        vm.prank(publishers[0]);
        oracle.report(152e6, 1e6);
        (uint256 p, uint256 s) = oracle.prices();
        assert(p == 151e6 && s == 1e6);
        vm.prank(publishers[1]);
        oracle.report(153e6, 1_001_000);
        (p, s) = oracle.prices();
        assert(p == 152e6 && s == 1e6);
        address[3] memory same = [alice, bob, alice];
        vm.expectRevert(PriceOracle.InvalidReporters.selector);
        new PriceOracle(same);
    }

    function testDebtUsesActualPriceAndDepegStopsNewRisk() public {
        _position(alice, 100 ether, 8_500e6);
        _price(100e6, 1e6);
        assert(pool.getHealthFactor(alice) == 1e18);
        vm.prank(keeper);
        vm.expectRevert(LendingPool.HealthyPosition.selector);
        pool.liquidate(alice, 1e6);
        _price(100e6, 1_100_000);
        assert(pool.getHealthFactor(alice) < 1e18);
        vm.prank(alice);
        vm.expectRevert(LendingPool.Depeg.selector);
        pool.borrow(1);
        vm.prank(keeper);
        (uint256 paid, uint256 seized) = pool.liquidate(alice, 1_000e6);
        assert(paid == 1_000e6 && seized == 11.88 ether);
    }

    function testPausedLiquidationAndWithdrawals() public {
        _position(alice, 1000 ether, 80_000e6);
        pool.setPaused(true);
        vm.startPrank(bob);
        vm.expectRevert(LendingPool.Paused.selector);
        pool.supply(1, bob);
        vm.expectRevert(LendingPool.Paused.selector);
        pool.borrow(1);
        vm.stopPrank();
        _price(90e6, 1e6);
        vm.prank(keeper);
        (uint256 paid, uint256 seized) = pool.liquidate(alice, 10_000e6);
        assert(paid == 10_000e6 && seized == 120 ether);
        assert(pool.debtOf(alice) == 70_000e6 && pool.collateralOf(alice) == 880 ether);
        vm.prank(alice);
        pool.repay(type(uint256).max);
        vm.prank(alice);
        pool.withdrawCollateral(880 ether);
        vm.prank(lender);
        pool.withdraw(100_000e6, lender);
        assert(pool.totalSupplyAssets() == 0);
    }

    function testCrashUsesReservesAndSocializesOnlyResidualLoss() public {
        _position(alice, 1_000 ether, 60_000e6);
        vm.warp(block.timestamp + 365 days);
        assert(pool.reserves() == 720e6);
        _price(54e6, 1e6);
        vm.prank(keeper);
        (uint256 paid, uint256 seized) = pool.liquidate(alice, type(uint256).max);
        assert(paid == 50_000e6 && seized == 1_000 ether);
        assert(pool.totalDebtAssets() == 0 && pool.reserves() == 0);
        assert(pool.supplyOf(lender) == 90_000e6 && pool.availableLiquidity() == 90_000e6);
    }

    function testDonationsCannotChangePriceAndClaimsStaySeparate() public {
        usdc.mint(address(pool), 1_000_000e6);
        assert(pool.availableLiquidity() == 100_000e6 && pool.supplyOf(lender) == 100_000e6);
        vm.prank(bob);
        pool.supply(10e6, alice);
        vm.prank(bob);
        vm.expectRevert(LendingPool.InsufficientShares.selector);
        pool.withdraw(10e6, bob);
        vm.prank(alice);
        pool.withdraw(10e6, bob);
        assert(pool.supplyOf(alice) == 0 && pool.totalSupplyAssets() == 100_000e6);
    }

    function testRollbackAndReentrantCallback() public {
        CallbackReceiver target = new CallbackReceiver(pool);
        target.deposit{value: 2 ether}();
        vm.expectRevert(LendingPool.TransferFailed.selector);
        target.withdraw(true);
        assert(pool.collateralOf(address(target)) == 2 ether);
        target.withdraw(false);
        assert(target.blocked() && pool.collateralOf(address(target)) == 1 ether);
    }

    function testFuzzSharesAndRepay(uint64 dt, uint64 secondLoan, uint64 partialPayment) public {
        _position(alice, 1000 ether, 50_000e6);
        vm.warp(block.timestamp + dt % (2 * 365 days));
        _price(150e6, 1e6);
        uint256 aliceDebt = pool.debtOf(alice);
        uint256 beforeSupply = pool.totalSupplyAssets();
        uint256 loan = secondLoan % 20_000e6 + 1;
        _position(bob, 1000 ether, loan);
        assert(pool.debtOf(bob) >= loan && pool.debtOf(bob) <= loan + 1);
        assert(pool.debtOf(alice) == aliceDebt);
        vm.startPrank(alice);
        pool.repay(1 + partialPayment % (aliceDebt - 1));
        pool.repay(type(uint256).max);
        vm.stopPrank();
        vm.prank(bob);
        pool.repay(type(uint256).max);
        assert(pool.totalDebtAssets() == 0 && pool.totalDebtShares() == 0);
        assert(pool.totalSupplyAssets() == beforeSupply);
    }

    function testFuzzLiquidation(uint64 price, uint64 requested) public {
        _position(alice, 1_000 ether, 60_000e6);
        uint256 usd = (price % 70 + 1) * 1e6;
        _price(usd, 1e6);
        uint256 amount = 1 + requested % 70_000e6;
        vm.prank(keeper);
        (uint256 paid, uint256 seized) = pool.liquidate(alice, amount);
        assert(paid <= amount && paid <= 60_000e6);
        assert(seized <= 1000 ether && seized % 1e9 == 0);
        assert(pool.collateralOf(alice) + seized == 1000 ether);
        assert(usdc.balanceOf(address(pool)) == 40_000e6 + paid);
        if (seized == 1000 ether) assert(pool.debtOf(alice) == 0);
        else assert(pool.debtOf(alice) + paid == 60_000e6);
    }
}
