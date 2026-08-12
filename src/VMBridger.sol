// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IBundler} from "./interfaces/IBundler.sol";
import {ITokenFactory} from "./interfaces/ITokenFactory.sol";
import {IVotemarket} from "./interfaces/IVotemarket.sol";

/// @notice Claims Yearn's Curve VoteMarket rewards on Arbitrum and bridges them to Ethereum.
/// @dev VoteMarket governance must configure this contract as the recipient for `YEARN_VOTER`.
contract VMBridger is Ownable2StepUpgradeable, UUPSUpgradeable, ReentrancyGuard {
    using Address for address payable;
    using SafeERC20 for IERC20;

    /// @notice A VoteMarket campaign and epoch to claim for Yearn.
    struct Claim {
        uint256 campaignId;
        uint256 epoch;
    }

    /// @notice A complete transaction recipe for the supplied claim candidates.
    struct ExecutionPlan {
        bool recipientReady;
        bool claimsPending;
        bool bridgePending;
        uint256 value;
        bytes data;
        address[] rewardTokens;
        address[] nativeTokens;
        uint256[] balances;
    }

    /// @dev Yearn's veCRV voter on Ethereum. VoteMarket accounts for its votes cross-chain.
    address public constant YEARN_VOTER = 0xF147b8125d2ef93FB6965Db97D6746952a133934;

    /// @dev The only supported destination chain.
    uint256 public constant ETHEREUM_CHAIN_ID = 1;

    /// @notice Accounts allowed to run claims and bridges.
    mapping(address executor => bool approved) public approvedExecutors;

    /// @notice Ethereum recipient for bridged rewards.
    address public l1Recipient;

    /// @notice VoteMarket used to claim Yearn's rewards.
    IVotemarket public votemarket;

    /// @notice Bundler used to bridge rewards.
    IBundler public bundler;

    /// @notice TokenFactory associated with `bundler`.
    ITokenFactory public tokenFactory;

    /// @notice Destination execution gas supplied to LaPoste.
    uint256 public destinationGasLimit;

    /// @notice Conservative native value recommended for bridge execution.
    uint256 public bridgeFeeBudget;

    /// @dev Reserved storage for future upgrades.
    // forge-lint: disable-next-line(mixed-case-variable)
    uint256[43] private __gap;

    error DuplicateRewardToken(address token);
    error EmptyInput();
    error InvalidFeeBudget();
    error InvalidGasLimit();
    error OwnershipRenunciationDisabled();
    error RecipientNotConfigured(address currentRecipient);
    error Unauthorized(address caller);
    error UnsupportedRewardToken(address token);
    error ZeroAddress();

    event DependenciesSet(address indexed votemarket, address indexed bundler, address indexed tokenFactory);
    event BridgeFeeBudgetSet(uint256 oldFeeBudget, uint256 newFeeBudget);
    event DestinationGasLimitSet(uint256 oldGasLimit, uint256 newGasLimit);
    event Executed(address indexed caller, uint256 claimsPaid, uint256 tokensBridged);
    event ExecutorSet(address indexed executor, bool approved);
    event L1RecipientSet(address indexed oldRecipient, address indexed newRecipient);
    event NativeRecovered(uint256 amount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes proxy ownership and production configuration.
    /// @param initialOwner Yearn multisig that controls configuration, upgrades, and recovery.
    /// @param initialExecutor Initial bot EOA.
    /// @param initialL1Recipient Ethereum recipient for bridged rewards.
    /// @param initialVotemarket Current Curve VoteMarket on Arbitrum.
    /// @param initialBundler Current VoteMarket/LaPoste Bundler on Arbitrum.
    /// @param initialDestinationGasLimit Destination execution gas supplied to LaPoste.
    /// @param initialBridgeFeeBudget Conservative native value recommended for bridge execution.
    function initialize(
        address initialOwner,
        address initialExecutor,
        address initialL1Recipient,
        address initialVotemarket,
        address initialBundler,
        uint256 initialDestinationGasLimit,
        uint256 initialBridgeFeeBudget
    ) external initializer {
        __Ownable_init(initialOwner);
        __Ownable2Step_init();

        if (initialExecutor == address(0) || initialL1Recipient == address(0)) revert ZeroAddress();
        if (initialDestinationGasLimit == 0) revert InvalidGasLimit();
        if (initialBridgeFeeBudget == 0) revert InvalidFeeBudget();

        approvedExecutors[initialExecutor] = true;
        l1Recipient = initialL1Recipient;
        destinationGasLimit = initialDestinationGasLimit;
        bridgeFeeBudget = initialBridgeFeeBudget;
        _setDependencies(initialVotemarket, initialBundler);

        emit ExecutorSet(initialExecutor, true);
        emit L1RecipientSet(address(0), initialL1Recipient);
        emit DestinationGasLimitSet(0, initialDestinationGasLimit);
        emit BridgeFeeBudgetSet(0, initialBridgeFeeBudget);
    }

    /// @notice Claims pending campaigns and bridges complete balances of the supplied reward tokens.
    /// @param claims VoteMarket campaign/epoch pairs discovered by the bot.
    /// @param rewardTokens Unique Arbitrum reward-token addresses returned by VoteMarket campaigns.
    /// @return claimsPaid Number of supplied claims that paid a non-zero reward.
    /// @return tokensBridged Number of non-zero reward-token balances bridged.
    /// @dev `msg.value` funds the bridge. LaPoste refunds excess value, which is returned to the caller.
    function execute(Claim[] calldata claims, address[] calldata rewardTokens)
        external
        payable
        nonReentrant
        returns (uint256 claimsPaid, uint256 tokensBridged)
    {
        if (msg.sender != owner() && !approvedExecutors[msg.sender]) revert Unauthorized(msg.sender);
        if (claims.length == 0 && rewardTokens.length == 0) revert EmptyInput();

        uint256 retainedNative = address(this).balance - msg.value;
        claimsPaid = _claim(claims);
        tokensBridged = _bridge(rewardTokens);

        uint256 refund = address(this).balance - retainedNative;
        if (refund != 0) payable(msg.sender).sendValue(refund);

        emit Executed(msg.sender, claimsPaid, tokensBridged);
    }

    /// @notice Builds the exact calldata and value needed to process supplied claim candidates.
    /// @dev Pending status is an idempotency check, not full VoteMarket eligibility proof. The caller
    /// should simulate the returned transaction before sending it. Empty `data` means no work is executable.
    function getExecutionPlan(Claim[] calldata claims) external view returns (ExecutionPlan memory plan) {
        IVotemarket currentVotemarket = votemarket;
        plan.recipientReady = currentVotemarket.recipients(YEARN_VOTER) == address(this);

        Claim[] memory pendingClaims = new Claim[](claims.length);
        uint256 pendingCount;

        for (uint256 i; i < claims.length; ++i) {
            Claim calldata item = claims[i];
            if (currentVotemarket.totalClaimedByAccount(item.campaignId, item.epoch, YEARN_VOTER) == 0) {
                pendingClaims[pendingCount] = item;
                ++pendingCount;
                plan.claimsPending = true;
            }
        }

        plan.rewardTokens = _deriveRewardTokens(currentVotemarket, claims);
        uint256 tokenCount = plan.rewardTokens.length;
        plan.nativeTokens = new address[](tokenCount);
        plan.balances = new uint256[](tokenCount);

        for (uint256 i; i < tokenCount; ++i) {
            address rewardToken = plan.rewardTokens[i];
            plan.nativeTokens[i] = _getNativeToken(rewardToken);
            plan.balances[i] = IERC20(rewardToken).balanceOf(address(this));
            if (plan.balances[i] != 0) plan.bridgePending = true;
        }

        uint256 executableClaimCount = plan.recipientReady ? pendingCount : 0;
        if (executableClaimCount == 0 && !plan.bridgePending) return plan;

        Claim[] memory executableClaims = new Claim[](executableClaimCount);
        for (uint256 i; i < executableClaimCount; ++i) {
            executableClaims[i] = pendingClaims[i];
        }

        plan.value = bridgeFeeBudget;
        plan.data = abi.encodeCall(VMBridger.execute, (executableClaims, plan.rewardTokens));
    }

    /// @notice Adds or removes an executor. The owner is always authorized.
    /// @param executor Account whose execution permission changes.
    /// @param approved New permission state.
    function setApprovedExecutor(address executor, bool approved) external onlyOwner {
        if (executor == address(0)) revert ZeroAddress();
        approvedExecutors[executor] = approved;
        emit ExecutorSet(executor, approved);
    }

    /// @notice Sets the fixed Ethereum recipient used by every bridge.
    /// @param newRecipient New recipient on Ethereum.
    function setL1Recipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();

        address oldRecipient = l1Recipient;
        l1Recipient = newRecipient;
        emit L1RecipientSet(oldRecipient, newRecipient);
    }

    /// @notice Updates VoteMarket and the Bundler together after an integration migration.
    /// @dev The new VoteMarket must already route Yearn rewards to this proxy. The
    /// TokenFactory is read from the Bundler to prevent mismatched configuration.
    function setDependencies(address newVotemarket, address newBundler) external onlyOwner {
        if (newVotemarket == address(0) || newBundler == address(0)) revert ZeroAddress();
        address currentRecipient = IVotemarket(newVotemarket).recipients(YEARN_VOTER);
        if (currentRecipient != address(this)) revert RecipientNotConfigured(currentRecipient);
        _setDependencies(newVotemarket, newBundler);
    }

    /// @notice Updates the destination execution gas policy used by every bridge.
    function setDestinationGasLimit(uint256 newGasLimit) external onlyOwner {
        if (newGasLimit == 0) revert InvalidGasLimit();

        uint256 oldGasLimit = destinationGasLimit;
        destinationGasLimit = newGasLimit;
        emit DestinationGasLimitSet(oldGasLimit, newGasLimit);
    }

    /// @notice Updates the conservative native value returned by `getExecutionPlan`.
    function setBridgeFeeBudget(uint256 newFeeBudget) external onlyOwner {
        if (newFeeBudget == 0) revert InvalidFeeBudget();

        uint256 oldFeeBudget = bridgeFeeBudget;
        bridgeFeeBudget = newFeeBudget;
        emit BridgeFeeBudgetSet(oldFeeBudget, newFeeBudget);
    }

    /// @notice Recovers an ERC-20 to the owner.
    /// @param token Token to recover.
    /// @param amount Amount to recover.
    function recoverERC20(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    /// @notice Recovers native currency to the owner.
    /// @param amount Amount to recover.
    function recoverNative(uint256 amount) external onlyOwner {
        payable(owner()).sendValue(amount);
        emit NativeRecovered(amount);
    }

    /// @dev Ownership must always remain recoverable by governance through a two-step transfer.
    function renounceOwnership() public pure override {
        revert OwnershipRenunciationDisabled();
    }

    function _claim(Claim[] calldata claims) private returns (uint256 claimsPaid) {
        IVotemarket currentVotemarket = votemarket;
        bool recipientChecked = false;

        for (uint256 i; i < claims.length; ++i) {
            Claim calldata item = claims[i];

            // Makes repeated/racing keeper submissions harmless and saves the external claim call.
            if (currentVotemarket.totalClaimedByAccount(item.campaignId, item.epoch, YEARN_VOTER) != 0) continue;

            if (!recipientChecked) {
                address currentRecipient = currentVotemarket.recipients(YEARN_VOTER);
                if (currentRecipient != address(this)) revert RecipientNotConfigured(currentRecipient);
                recipientChecked = true;
            }

            if (currentVotemarket.claim(item.campaignId, YEARN_VOTER, item.epoch, "") != 0) ++claimsPaid;
        }
    }

    function _bridge(address[] calldata rewardTokens) private returns (uint256 tokensBridged) {
        uint256 length = rewardTokens.length;
        if (length == 0) return 0;

        IBundler currentBundler = bundler;
        address[] memory nativeTokens = new address[](length);
        uint256[] memory amounts = new uint256[](length);

        for (uint256 i; i < length; ++i) {
            address rewardToken = rewardTokens[i];
            address nativeToken = _validateRewardToken(rewardTokens, i, rewardToken);

            IERC20 token = IERC20(rewardToken);
            uint256 amount = token.balanceOf(address(this));
            if (amount > 0) {
                nativeTokens[tokensBridged] = nativeToken;
                amounts[tokensBridged] = amount;
                token.forceApprove(address(currentBundler), amount);
                ++tokensBridged;
            }
        }

        if (tokensBridged == 0) return 0;

        // The Bundler requires equal, densely packed arrays. Filter out the zero-balance tail.
        address[] memory packedNativeTokens = new address[](tokensBridged);
        uint256[] memory packedAmounts = new uint256[](tokensBridged);
        for (uint256 i; i < tokensBridged; ++i) {
            packedNativeTokens[i] = nativeTokens[i];
            packedAmounts[i] = amounts[i];
        }

        currentBundler.bridge{value: msg.value}(
            packedNativeTokens, packedAmounts, ETHEREUM_CHAIN_ID, destinationGasLimit, l1Recipient
        );
    }

    /// @dev Proves `rewardToken` is the canonical Arbitrum wrapper and returns the
    /// mainnet token address required by the Bundler. Duplicates are rejected because
    /// each entry bridges the wrapper's full balance.
    function _validateRewardToken(address[] calldata rewardTokens, uint256 index, address rewardToken)
        private
        view
        returns (address nativeToken)
    {
        nativeToken = _getNativeToken(rewardToken);

        for (uint256 i; i < index; ++i) {
            if (rewardTokens[i] == rewardToken) revert DuplicateRewardToken(rewardToken);
        }
    }

    function _deriveRewardTokens(IVotemarket currentVotemarket, Claim[] calldata claims)
        private
        view
        returns (address[] memory rewardTokens)
    {
        address[] memory uniqueRewardTokens = new address[](claims.length);
        uint256 tokenCount;

        for (uint256 i; i < claims.length; ++i) {
            uint256 campaignId = claims[i].campaignId;
            bool campaignSeen;
            for (uint256 j; j < i; ++j) {
                if (claims[j].campaignId == campaignId) {
                    campaignSeen = true;
                    break;
                }
            }
            if (campaignSeen) continue;

            IVotemarket.Campaign memory campaign = currentVotemarket.getCampaign(campaignId);
            address rewardToken = campaign.rewardToken;
            bool tokenSeen;
            for (uint256 j; j < tokenCount; ++j) {
                if (uniqueRewardTokens[j] == rewardToken) {
                    tokenSeen = true;
                    break;
                }
            }
            if (!tokenSeen) {
                uniqueRewardTokens[tokenCount] = rewardToken;
                ++tokenCount;
            }
        }

        rewardTokens = new address[](tokenCount);
        for (uint256 i; i < tokenCount; ++i) {
            rewardTokens[i] = uniqueRewardTokens[i];
        }
    }

    function _getNativeToken(address rewardToken) private view returns (address nativeToken) {
        ITokenFactory currentTokenFactory = tokenFactory;
        nativeToken = currentTokenFactory.nativeTokens(rewardToken);
        if (
            rewardToken == address(0) || nativeToken == address(0)
                || currentTokenFactory.wrappedTokens(nativeToken) != rewardToken
        ) revert UnsupportedRewardToken(rewardToken);
    }

    function _setDependencies(address newVotemarket, address newBundler) private {
        if (newVotemarket == address(0) || newBundler == address(0)) revert ZeroAddress();

        address newTokenFactory = IBundler(newBundler).TOKEN_FACTORY();
        if (newTokenFactory == address(0)) revert ZeroAddress();

        votemarket = IVotemarket(newVotemarket);
        bundler = IBundler(newBundler);
        tokenFactory = ITokenFactory(newTokenFactory);
        emit DependenciesSet(newVotemarket, newBundler, newTokenFactory);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @dev Receives LaPoste bridge-fee refunds.
    receive() external payable {}
}
