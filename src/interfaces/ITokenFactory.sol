// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @notice Minimal interface for LaPoste token address resolution.
interface ITokenFactory {
    function nativeTokens(address wrappedToken) external view returns (address);

    function wrappedTokens(address nativeToken) external view returns (address);
}
