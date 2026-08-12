// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @notice Minimal interface for claiming and checking Yearn's VoteMarket rewards.
interface IVotemarket {
    function claim(uint256 campaignId, address account, uint256 epoch, bytes calldata hookData)
        external
        returns (uint256 claimed);

    function recipients(address account) external view returns (address);

    function totalClaimedByAccount(uint256 campaignId, uint256 epoch, address account) external view returns (uint256);
}
