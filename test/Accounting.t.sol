// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MarketBase, LendingPool, PriceOracle, Vm} from "./MarketBase.sol";
import {StdInvariant} from "../lib/forge-std/StdInvariant.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev All handler calls satisfy known preconditions, so any unexpected revert fails the campaign.
contract Handler {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    LendingPool internal pool;
    PriceOracle internal oracle;
    address[4] internal actors;
    uint256 internal price = 150e6;

    constructor(LendingPool pool_, PriceOracle oracle_, address[4] memory actors_) {
        pool = pool_;
        oracle = oracle_;
        actors = actors_;
    }

    function advanceAndReprice(uint256 seconds_, uint256 usd) external {
        vm.warp(block.timestamp + seconds_ % (12 hours));
        price = (10 + usd % 240) * 1e6;
        for (uint256 i; i < 3; ++i) {
            address who = oracle.reporters(i);
            vm.prank(who);
            oracle.report(price, 1e6);
        }
    }

    function deposit(uint256 seed, uint256 tao) external {
        uint256 amount = (tao % 500 + 1) * 1 ether;
        vm.prank(actors[seed % 4]);
        pool.depositCollateral{value: amount}(amount);
    }

    function withdrawCollateral(uint256 seed) external {
        address who = actors[seed % 4];
        uint256 amount = pool.collateralOf(who);
        if (amount == 0 || pool.debtOf(who) > 0) return;
        vm.prank(who);
        pool.withdrawCollateral(amount);
    }

    function supply(uint256 seed, uint256 usdc) external {
        address who = actors[seed % 4];
        if (pool.totalSupplyShares() != 0 && pool.totalSupplyAssets() == 0) return;
        vm.prank(who);
        pool.supply(1 + usdc % 5_000e6, who);
    }

    function withdraw(uint256 seed, uint256 usdc) external {
        address who = actors[seed % 4];
        uint256 maxAmount = Math.min(pool.supplyOf(who), pool.availableLiquidity());
        if (maxAmount == 0) return;
        vm.prank(who);
        pool.withdraw(1 + usdc % maxAmount, who);
    }

    function borrow(uint256 seed, uint256 usdc) external {
        address who = actors[seed % 4];
        uint256 credit = pool.collateralOf(who) * price / 1e18 * 8000 / 10_000;
        uint256 owed = pool.debtOf(who);
        if (credit <= owed + 1) return;
        uint256 maxAmount = Math.min(credit - owed - 1, pool.availableLiquidity());
        if (maxAmount == 0) return;
        vm.prank(who);
        pool.borrow(1 + usdc % maxAmount);
        assert(pool.debtOf(who) <= credit);
    }

    function repay(uint256 seed, uint256 usdc) external {
        address who = actors[seed % 4];
        uint256 due = pool.debtOf(who);
        if (due == 0) return;
        vm.prank(who);
        pool.repay(usdc % 2 == 0 ? type(uint256).max : 1 + usdc % due);
    }

    function liquidate(uint256 seed) external {
        address who = actors[seed % 4];
        if (pool.getHealthFactor(who) >= 1e18) return;
        vm.prank(actors[(seed % 4 + 1) % 4]);
        pool.liquidate(who, type(uint256).max);
        assert(pool.debtOf(who) == 0);
    }
}

contract AccountingTest is MarketBase, StdInvariant {
    address[4] private accounts = [alice, bob, lender, keeper];

    function setUp() public override {
        super.setUp();
        _position(alice, 1_000 ether, 50_000e6);
        _position(bob, 100 ether, 5_000e6);
        targetContract(address(new Handler(pool, oracle, accounts)));
    }

    function invariant_ShareAssetsCollateralAndDebtConservation() public view {
        uint256 collateral;
        uint256 deposits;
        uint256 loans;
        uint256 supplyShares;
        uint256 debtShares;
        uint256 tokenSum = usdc.balanceOf(address(pool));
        for (uint256 i; i < accounts.length; ++i) {
            address who = accounts[i];
            collateral += pool.collateralOf(who);
            deposits += pool.supplyOf(who);
            loans += pool.debtOf(who);
            supplyShares += pool.supplyShares(who);
            debtShares += pool.debtShares(who);
            tokenSum += usdc.balanceOf(who);
            assert(pool.collateralOf(who) % 1e9 == 0);
            if (pool.debtOf(who) > 0) assert(pool.collateralOf(who) > 0);
        }
        assert(tokenSum == usdc.totalSupply());
        assert(collateral == address(pool).balance && collateral == pool.totalCollateral());
        assert(supplyShares == pool.totalSupplyShares());
        assert(debtShares == pool.totalDebtShares());
        assert((debtShares == 0) == (pool.totalDebtAssets() == 0));
        assert(deposits <= pool.totalSupplyAssets() && pool.totalSupplyAssets() - deposits < accounts.length);
        assert(loans >= pool.totalDebtAssets() && loans - pool.totalDebtAssets() < accounts.length);
        assert(usdc.balanceOf(address(pool)) + pool.totalDebtAssets() == pool.totalSupplyAssets() + pool.reserves());
        assert(pool.availableLiquidity() <= usdc.balanceOf(address(pool)));
    }
}
