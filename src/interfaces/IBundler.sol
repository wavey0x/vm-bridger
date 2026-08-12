// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @notice Minimal interface for bridging LaPoste wrappers to their native chain.
interface IBundler {
    function TOKEN_FACTORY() external view returns (address);

    function bridge(
        address[] memory nativeTokens,
        uint256[] memory amounts,
        uint256 destinationChainId,
        uint256 additionalGasLimit,
        address receiver
    ) external payable;
}
