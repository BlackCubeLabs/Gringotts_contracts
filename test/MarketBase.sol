// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {LendingPool} from "../src/LendingPool.sol";
import {PriceOracle} from "../src/PriceOracle.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

interface Vm {
    function prank(address) external;
    function startPrank(address) external;
    function stopPrank() external;
    function deal(address, uint256) external;
    function warp(uint256) external;
    function getBlockTimestamp() external view returns (uint256);
    function chainId(uint256) external;
    function expectRevert(bytes4) external;
    function expectRevert(bytes calldata) external;
}

abstract contract MarketBase {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant alice = address(0xA11CE);
    address internal constant bob = address(0xB0B);
    address internal constant lender = address(0xD11);
    address internal constant keeper = address(0xF11);
    address[3] internal publishers = [address(0x101), address(0x102), address(0x103)];
    LendingPool internal pool;
    MockUSDC internal usdc;
    PriceOracle internal oracle;

    function setUp() public virtual {
        oracle = new PriceOracle(publishers);
        usdc = new MockUSDC();
        pool = new LendingPool(address(usdc), address(oracle), address(this));
        _price(150e6, 1e6);
        for (uint256 i; i < 4; ++i) {
            address who = [alice, bob, lender, keeper][i];
            vm.deal(who, 500_000 ether);
            usdc.mint(who, 50_000_000e6);
            vm.prank(who);
            usdc.approve(address(pool), type(uint256).max);
        }
        vm.prank(lender);
        pool.supply(100_000e6, lender);
    }

    function _price(uint256 tao, uint256 stable) internal {
        for (uint256 i; i < publishers.length; ++i) {
            vm.prank(publishers[i]);
            oracle.report(tao, stable);
        }
    }

    function _position(address who, uint256 tao, uint256 amount) internal {
        vm.startPrank(who);
        pool.depositCollateral{value: tao}(tao);
        if (amount > 0) pool.borrow(amount);
        vm.stopPrank();
    }
}
