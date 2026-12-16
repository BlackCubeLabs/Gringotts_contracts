// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Three distinct, directly authenticated local publishers. No subnet inputs.
contract PriceOracle {
    struct Quote {
        uint256 tao;
        uint256 usdc;
        uint256 timestamp;
    }

    uint256 public constant MAX_AGE = 1 hours;
    uint256 public constant MAX_DEVIATION_BPS = 500;
    address[3] public reporters;
    mapping(address => Quote) public quotes;
    error InvalidReporters();
    error Unauthorized();
    error InvalidPrice();
    error NoQuorum();
    event Reported(address indexed reporter, uint256 taoUsd, uint256 usdcUsd, uint256 timestamp);

    constructor(address[3] memory reporters_) {
        require(block.chainid == 31337, "local only");
        address a = reporters_[0];
        address b = reporters_[1];
        address c = reporters_[2];
        if (a == address(0) || b == address(0) || c == address(0) || a == b || a == c || b == c) {
            revert InvalidReporters();
        }
        reporters = reporters_;
    }

    /// @dev USD prices use six decimals. Recorded time is the local publication time.
    function report(uint256 taoUsd, uint256 usdcUsd) external {
        if (msg.sender != reporters[0] && msg.sender != reporters[1] && msg.sender != reporters[2]) {
            revert Unauthorized();
        }
        if (taoUsd == 0 || usdcUsd == 0 || taoUsd > 1e15 || usdcUsd > 1e9) revert InvalidPrice();
        quotes[msg.sender] = Quote(taoUsd, usdcUsd, block.timestamp);
        emit Reported(msg.sender, taoUsd, usdcUsd, block.timestamp);
    }

    function prices() public view returns (uint256 taoUsd, uint256 usdcUsd) {
        Quote memory a = quotes[reporters[0]];
        Quote memory b = quotes[reporters[1]];
        Quote memory c = quotes[reporters[2]];
        bool ab = _agree(a, b);
        bool ac = _agree(a, c);
        bool bc = _agree(b, c);
        if ((ab && ac) || (ab && bc) || (ac && bc)) {
            return (_median(a.tao, b.tao, c.tao), _median(a.usdc, b.usdc, c.usdc));
        }
        // A single qualified pair uses its more conservative collateral/debt ratio.
        if (ab) return (Math.min(a.tao, b.tao), Math.max(a.usdc, b.usdc));
        if (ac) return (Math.min(a.tao, c.tao), Math.max(a.usdc, c.usdc));
        if (bc) return (Math.min(b.tao, c.tao), Math.max(b.usdc, c.usdc));
        revert NoQuorum();
    }

    function _agree(Quote memory x, Quote memory y) private view returns (bool) {
        return x.tao > 0 && y.tao > 0 && block.timestamp <= Math.min(x.timestamp, y.timestamp) + MAX_AGE
            && _near(x.tao, y.tao) && _near(x.usdc, y.usdc);
    }

    function _near(uint256 x, uint256 y) private pure returns (bool) {
        return Math.max(x, y) * 10_000 <= Math.min(x, y) * (10_000 + MAX_DEVIATION_BPS);
    }

    function _median(uint256 x, uint256 y, uint256 z) private pure returns (uint256) {
        return Math.max(Math.min(x, y), Math.min(Math.max(x, y), z));
    }
}
