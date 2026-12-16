// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice All rates are annualized in basis points. The kink is at 80% utilization.
library InterestRateModel {
    function borrowRate(uint256 utilization) internal pure returns (uint256) {
        if (utilization <= 8_000) return 200 + (utilization + 9) / 10;
        return 1000 + (utilization - 8_000) * 2;
    }
}
