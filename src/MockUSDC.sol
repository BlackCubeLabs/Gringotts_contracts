// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Anvil-only faucet. Never use as a real asset.
contract MockUSDC is ERC20 {
    constructor() ERC20("Local mock USDC", "mUSDC") {
        require(block.chainid == 31337, "local only");
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address receiver, uint256 assets) external {
        _mint(receiver, assets);
    }
}
