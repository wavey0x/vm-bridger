// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {VMBridger} from "../src/VMBridger.sol";
import {IVotemarket} from "../src/interfaces/IVotemarket.sol";
import {IERC20Supply, ILaPoste, ILiveBundler, ISafe, IVotemarketGovernance, Setup} from "./Setup.sol";

contract VMBridgerForkTest is Setup {
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function testLiveConfigurationAtForkHead() external view {
        assertEq(block.chainid, 42_161, CHAIN);
        assertNotEq(address(bridger), address(implementation));
        assertEq(_implementationAddress(), address(implementation));
        assertEq(bridger.owner(), YLOCKERS_SAFE);
        assertTrue(bridger.approvedExecutors(OPERATOR));
        assertEq(bridger.l1Recipient(), FEE_BURNER);
        assertEq(bridger.destinationGasLimit(), DESTINATION_GAS_LIMIT);
        assertEq(bridger.bridgeFeeBudget(), BRIDGE_FEE_BUDGET);
        assertEq(bridger.YEARN_VOTER(), YEARN_VOTER);
        assertEq(address(bridger.votemarket()), VOTEMARKET);
        assertEq(address(bridger.bundler()), BUNDLER);
        assertEq(address(bridger.tokenFactory()), TOKEN_FACTORY);
        assertEq(bridger.ETHEREUM_CHAIN_ID(), 1);

        ILiveBundler liveBundler = ILiveBundler(address(bridger.bundler()));
        assertEq(liveBundler.LA_POSTE(), LA_POSTE);
        assertEq(liveBundler.TOKEN_FACTORY(), TOKEN_FACTORY);
        assertEq(ISafe(YLOCKERS_SAFE).getThreshold(), 2);
        assertEq(IVotemarket(VOTEMARKET).recipients(YEARN_VOTER), CURRENT_YEARN_RECIPIENT);
        assertEq(IVotemarketGovernance(VOTEMARKET).governance(), VOTEMARKET_GOVERNANCE);
        assertEq(bridger.tokenFactory().nativeTokens(P_WFRAX), L1_FRAX);
        assertEq(bridger.tokenFactory().wrappedTokens(L1_FRAX), P_WFRAX);
        assertEq(IVotemarket(VOTEMARKET).getCampaign(SETTLED_CAMPAIGN).rewardToken, P_WFRAX);
        assertGt(IVotemarket(VOTEMARKET).totalClaimedByAccount(SETTLED_CAMPAIGN, SETTLED_EPOCH, YEARN_VOTER), 0);
    }

    function testExecutionPlanReportsNoWorkThenBridgeOnly() external {
        VMBridger.Claim[] memory claims = _settledClaims();
        address[] memory rewards = _rewards();

        VMBridger.ExecutionPlan memory plan = bridger.getExecutionPlan(claims);
        assertFalse(plan.recipientReady);
        assertFalse(plan.claimsPending);
        assertFalse(plan.bridgePending);
        assertEq(plan.value, 0);
        assertEq(plan.data.length, 0);
        assertEq(plan.rewardTokens.length, 1);
        assertEq(plan.rewardTokens[0], P_WFRAX);
        assertEq(plan.nativeTokens[0], L1_FRAX);
        assertEq(plan.balances[0], 0);

        _configureRecipient();
        _seedReward(BRIDGE_AMOUNT);

        plan = bridger.getExecutionPlan(claims);
        assertTrue(plan.recipientReady);
        assertFalse(plan.claimsPending);
        assertTrue(plan.bridgePending);
        assertEq(plan.value, BRIDGE_FEE_BUDGET);
        assertEq(plan.data, abi.encodeCall(VMBridger.execute, (new VMBridger.Claim[](0), rewards)));
        assertEq(plan.rewardTokens[0], P_WFRAX);
        assertEq(plan.nativeTokens[0], L1_FRAX);
        assertEq(plan.balances[0], BRIDGE_AMOUNT);
    }

    function testExecutionPlanReportsBlockedClaimsThenExactCombinedCall() external {
        VMBridger.Claim[] memory claims = _unclaimedInput();
        address[] memory rewards = _rewards();

        assertEq(IVotemarket(VOTEMARKET).totalClaimedByAccount(UNCLAIMED_CAMPAIGN, UNCLAIMED_EPOCH, YEARN_VOTER), 0);

        VMBridger.ExecutionPlan memory plan = bridger.getExecutionPlan(claims);
        assertFalse(plan.recipientReady);
        assertTrue(plan.claimsPending);
        assertFalse(plan.bridgePending);
        assertEq(plan.value, 0);
        assertEq(plan.data.length, 0);
        assertEq(plan.rewardTokens[0], P_WFRAX);
        assertEq(plan.nativeTokens[0], L1_FRAX);
        assertEq(plan.balances[0], 0);

        _seedReward(BRIDGE_AMOUNT);
        plan = bridger.getExecutionPlan(claims);
        assertFalse(plan.recipientReady);
        assertTrue(plan.claimsPending);
        assertTrue(plan.bridgePending);
        assertEq(plan.value, BRIDGE_FEE_BUDGET);
        assertEq(plan.data, abi.encodeCall(VMBridger.execute, (new VMBridger.Claim[](0), rewards)));

        _configureRecipient();
        plan = bridger.getExecutionPlan(claims);
        assertTrue(plan.recipientReady);
        assertTrue(plan.claimsPending);
        assertTrue(plan.bridgePending);
        assertEq(plan.value, BRIDGE_FEE_BUDGET);
        assertEq(plan.data, abi.encodeCall(VMBridger.execute, (claims, rewards)));
    }

    function testExecutionPlanFiltersSettledClaimsAndDeduplicatesCampaignTokens() external {
        VMBridger.Claim[] memory claims = new VMBridger.Claim[](2);
        claims[0] = _settledClaims()[0];
        claims[1] = _unclaimedInput()[0];
        VMBridger.Claim[] memory expectedClaims = _unclaimedInput();

        _configureRecipient();
        VMBridger.ExecutionPlan memory plan = bridger.getExecutionPlan(claims);

        assertTrue(plan.claimsPending);
        assertEq(plan.rewardTokens.length, 1);
        assertEq(plan.rewardTokens[0], P_WFRAX);
        assertEq(plan.data, abi.encodeCall(VMBridger.execute, (expectedClaims, _rewards())));
    }

    function testExecuteBridgesRealWrappedTokenThroughLiveContracts() external {
        _configureRecipient();
        _seedReward(BRIDGE_AMOUNT);

        VMBridger.Claim[] memory claims = _settledClaims();
        uint256 supplyBefore = IERC20Supply(P_WFRAX).totalSupply();
        uint256 nonceBefore = ILaPoste(LA_POSTE).sentNonces(1);
        uint256 retainedNative = 0.25 ether;
        _fundBridger(retainedNative);

        VMBridger.ExecutionPlan memory plan = bridger.getExecutionPlan(claims);
        assertTrue(plan.bridgePending);
        assertEq(plan.value, BRIDGE_FEE_BUDGET);

        vm.deal(OPERATOR, plan.value);
        uint256 operatorBalanceBefore = OPERATOR.balance;

        vm.expectEmit(true, false, false, true, address(bridger));
        emit VMBridger.Executed(OPERATOR, 0, 1);
        vm.prank(OPERATOR);
        (bool success, bytes memory result) = address(bridger).call{value: plan.value}(plan.data);
        assertTrue(success);
        (uint256 claimsPaid, uint256 tokensBridged) = abi.decode(result, (uint256, uint256));

        assertEq(claimsPaid, 0);
        assertEq(tokensBridged, 1);
        assertEq(supplyBefore - IERC20Supply(P_WFRAX).totalSupply(), BRIDGE_AMOUNT);
        assertEq(IERC20(P_WFRAX).balanceOf(address(bridger)), 0);
        assertEq(IERC20(P_WFRAX).allowance(address(bridger), BUNDLER), 0);
        assertEq(address(bridger).balance, retainedNative);
        assertEq(ILaPoste(LA_POSTE).sentNonces(1), nonceBefore + 1);
        assertGt(operatorBalanceBefore - OPERATOR.balance, 0);
        assertLt(operatorBalanceBefore - OPERATOR.balance, BRIDGE_FEE_BUDGET);

        plan = bridger.getExecutionPlan(claims);
        assertFalse(plan.claimsPending);
        assertFalse(plan.bridgePending);
        assertEq(plan.value, 0);
        assertEq(plan.data.length, 0);
        assertEq(plan.balances[0], 0);
    }

    function testExecuteRejectsUnclaimedInputUntilRecipientIsConfigured() external {
        vm.expectRevert(abi.encodeWithSelector(VMBridger.RecipientNotConfigured.selector, CURRENT_YEARN_RECIPIENT));
        vm.prank(OPERATOR);
        bridger.execute(_unclaimedInput(), new address[](0));
    }

    function testExecuteSkipsSettledClaim() external {
        vm.prank(OPERATOR);
        (uint256 claimsPaid, uint256 tokensBridged) = bridger.execute(_settledClaims(), new address[](0));

        assertEq(claimsPaid, 0);
        assertEq(tokensBridged, 0);
    }

    function testRejectsUnauthorizedEmptyUnsupportedAndDuplicateInputs() external {
        vm.expectRevert(abi.encodeWithSelector(VMBridger.Unauthorized.selector, STRANGER));
        vm.prank(STRANGER);
        bridger.execute(_settledClaims(), new address[](0));

        vm.expectRevert(VMBridger.EmptyInput.selector);
        vm.prank(OPERATOR);
        bridger.execute(new VMBridger.Claim[](0), new address[](0));

        address unsupported = address(0xdead);
        address[] memory unsupportedRewards = new address[](1);
        unsupportedRewards[0] = unsupported;
        vm.expectRevert(abi.encodeWithSelector(VMBridger.UnsupportedRewardToken.selector, unsupported));
        vm.prank(OPERATOR);
        bridger.execute(new VMBridger.Claim[](0), unsupportedRewards);

        address[] memory duplicateRewards = new address[](2);
        duplicateRewards[0] = P_WFRAX;
        duplicateRewards[1] = P_WFRAX;
        vm.expectRevert(abi.encodeWithSelector(VMBridger.DuplicateRewardToken.selector, P_WFRAX));
        vm.prank(OPERATOR);
        bridger.execute(new VMBridger.Claim[](0), duplicateRewards);
    }

    function testOwnerManagesExecutorsAndRecipient() external {
        vm.expectRevert();
        vm.prank(OPERATOR);
        bridger.setApprovedExecutor(STRANGER, true);

        vm.startPrank(YLOCKERS_SAFE);
        vm.expectEmit(true, false, false, true, address(bridger));
        emit VMBridger.ExecutorSet(STRANGER, true);
        bridger.setApprovedExecutor(STRANGER, true);

        bridger.setApprovedExecutor(OPERATOR, false);

        vm.expectEmit(true, true, false, true, address(bridger));
        emit VMBridger.L1RecipientSet(FEE_BURNER, address(0x1234));
        bridger.setL1Recipient(address(0x1234));
        vm.stopPrank();

        assertTrue(bridger.approvedExecutors(STRANGER));
        assertFalse(bridger.approvedExecutors(OPERATOR));
        assertEq(bridger.l1Recipient(), address(0x1234));

        vm.expectRevert(abi.encodeWithSelector(VMBridger.Unauthorized.selector, OPERATOR));
        vm.prank(OPERATOR);
        bridger.execute(_settledClaims(), new address[](0));

        vm.prank(YLOCKERS_SAFE);
        bridger.execute(_settledClaims(), new address[](0));
    }

    function testOwnerRepointsDependenciesAndUpdatesBridgePolicy() external {
        vm.expectRevert();
        vm.prank(OPERATOR);
        bridger.setDestinationGasLimit(1_200_000);

        vm.expectRevert();
        vm.prank(OPERATOR);
        bridger.setBridgeFeeBudget(2 ether);

        vm.expectRevert(abi.encodeWithSelector(VMBridger.RecipientNotConfigured.selector, CURRENT_YEARN_RECIPIENT));
        vm.prank(YLOCKERS_SAFE);
        bridger.setDependencies(LEGACY_VOTEMARKET, BUNDLER);

        _configureRecipient(LEGACY_VOTEMARKET);

        vm.startPrank(YLOCKERS_SAFE);
        vm.expectEmit(true, true, true, true, address(bridger));
        emit VMBridger.DependenciesSet(LEGACY_VOTEMARKET, BUNDLER, TOKEN_FACTORY);
        bridger.setDependencies(LEGACY_VOTEMARKET, BUNDLER);

        vm.expectEmit(false, false, false, true, address(bridger));
        emit VMBridger.DestinationGasLimitSet(DESTINATION_GAS_LIMIT, 1_200_000);
        bridger.setDestinationGasLimit(1_200_000);

        vm.expectEmit(false, false, false, true, address(bridger));
        emit VMBridger.BridgeFeeBudgetSet(BRIDGE_FEE_BUDGET, 2 ether);
        bridger.setBridgeFeeBudget(2 ether);
        vm.stopPrank();

        assertEq(address(bridger.votemarket()), LEGACY_VOTEMARKET);
        assertEq(address(bridger.bundler()), BUNDLER);
        assertEq(address(bridger.tokenFactory()), TOKEN_FACTORY);
        assertEq(bridger.destinationGasLimit(), 1_200_000);
        assertEq(bridger.bridgeFeeBudget(), 2 ether);
    }

    function testRejectsInvalidConfigurationAndOwnershipRenunciation() external {
        vm.expectRevert(VMBridger.ZeroAddress.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.setApprovedExecutor(address(0), true);

        vm.expectRevert(VMBridger.ZeroAddress.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.setL1Recipient(address(0));

        vm.expectRevert(VMBridger.ZeroAddress.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.setDependencies(address(0), BUNDLER);

        vm.expectRevert(VMBridger.InvalidGasLimit.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.setDestinationGasLimit(0);

        vm.expectRevert(VMBridger.InvalidFeeBudget.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.setBridgeFeeBudget(0);

        vm.expectRevert(VMBridger.OwnershipRenunciationDisabled.selector);
        vm.prank(YLOCKERS_SAFE);
        bridger.renounceOwnership();
    }

    function testInitializersAreLocked() external {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(
            YLOCKERS_SAFE, OPERATOR, FEE_BURNER, VOTEMARKET, BUNDLER, DESTINATION_GAS_LIMIT, BRIDGE_FEE_BUDGET
        );

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        bridger.initialize(
            YLOCKERS_SAFE, OPERATOR, FEE_BURNER, VOTEMARKET, BUNDLER, DESTINATION_GAS_LIMIT, BRIDGE_FEE_BUDGET
        );

        VMBridger invalidImplementation = new VMBridger();
        bytes memory invalidInitializer = abi.encodeCall(
            VMBridger.initialize,
            (YLOCKERS_SAFE, address(0), FEE_BURNER, VOTEMARKET, BUNDLER, DESTINATION_GAS_LIMIT, BRIDGE_FEE_BUDGET)
        );
        vm.expectRevert(VMBridger.ZeroAddress.selector);
        new ERC1967Proxy(address(invalidImplementation), invalidInitializer);

        VMBridger zeroBudgetImplementation = new VMBridger();
        bytes memory zeroBudgetInitializer = abi.encodeCall(
            VMBridger.initialize, (YLOCKERS_SAFE, OPERATOR, FEE_BURNER, VOTEMARKET, BUNDLER, DESTINATION_GAS_LIMIT, 0)
        );
        vm.expectRevert(VMBridger.InvalidFeeBudget.selector);
        new ERC1967Proxy(address(zeroBudgetImplementation), zeroBudgetInitializer);
    }

    function testOnlyOwnerUpgradesAndStorageSurvives() external {
        vm.prank(YLOCKERS_SAFE);
        bridger.setApprovedExecutor(STRANGER, true);

        VMBridger nextImplementation = new VMBridger();

        vm.expectRevert();
        vm.prank(OPERATOR);
        bridger.upgradeToAndCall(address(nextImplementation), "");

        vm.prank(YLOCKERS_SAFE);
        bridger.upgradeToAndCall(address(nextImplementation), "");

        assertEq(_implementationAddress(), address(nextImplementation));
        assertEq(bridger.owner(), YLOCKERS_SAFE);
        assertTrue(bridger.approvedExecutors(OPERATOR));
        assertTrue(bridger.approvedExecutors(STRANGER));
        assertEq(bridger.l1Recipient(), FEE_BURNER);
        assertEq(address(bridger.votemarket()), VOTEMARKET);
        assertEq(address(bridger.bundler()), BUNDLER);
        assertEq(address(bridger.tokenFactory()), TOKEN_FACTORY);
        assertEq(bridger.destinationGasLimit(), DESTINATION_GAS_LIMIT);
        assertEq(bridger.bridgeFeeBudget(), BRIDGE_FEE_BUDGET);

        vm.prank(STRANGER);
        bridger.execute(_settledClaims(), new address[](0));
    }

    function testOwnerRecoversRealERC20AndNativeBalances() external {
        _seedReward(BRIDGE_AMOUNT);
        uint256 nativeAmount = 0.25 ether;
        _fundBridger(nativeAmount);

        uint256 ownerTokenBalanceBefore = IERC20(P_WFRAX).balanceOf(YLOCKERS_SAFE);
        uint256 ownerNativeBalanceBefore = YLOCKERS_SAFE.balance;

        vm.startPrank(YLOCKERS_SAFE);
        bridger.recoverERC20(P_WFRAX, BRIDGE_AMOUNT);

        vm.expectEmit(false, false, false, true, address(bridger));
        emit VMBridger.NativeRecovered(nativeAmount);
        bridger.recoverNative(nativeAmount);
        vm.stopPrank();

        assertEq(IERC20(P_WFRAX).balanceOf(YLOCKERS_SAFE), ownerTokenBalanceBefore + BRIDGE_AMOUNT);
        assertEq(YLOCKERS_SAFE.balance, ownerNativeBalanceBefore + nativeAmount);
        assertEq(IERC20(P_WFRAX).balanceOf(address(bridger)), 0);
        assertEq(address(bridger).balance, 0);
    }

    function _implementationAddress() private view returns (address) {
        return address(uint160(uint256(vm.load(address(bridger), IMPLEMENTATION_SLOT))));
    }
}
