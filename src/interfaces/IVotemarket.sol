// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @notice Minimal interface for claiming and checking Yearn's VoteMarket rewards.
interface IVotemarket {
    struct Campaign {
        uint256 chainId;
        address gauge;
        address manager;
        address rewardToken;
        uint8 numberOfPeriods;
        uint256 maxRewardPerVote;
        uint256 totalRewardAmount;
        uint256 totalDistributed;
        uint256 startTimestamp;
        uint256 endTimestamp;
        address hook;
    }

    function claim(uint256 campaignId, address account, uint256 epoch, bytes calldata hookData)
        external
        returns (uint256 claimed);

    function getCampaign(uint256 campaignId) external view returns (Campaign memory);

    function recipients(address account) external view returns (address);

    function totalClaimedByAccount(uint256 campaignId, uint256 epoch, address account) external view returns (uint256);
}
