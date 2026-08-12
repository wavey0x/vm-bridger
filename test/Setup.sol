// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {VMBridger} from "../src/VMBridger.sol";
import {IBundler} from "../src/interfaces/IBundler.sol";
import {IVotemarket} from "../src/interfaces/IVotemarket.sol";

interface IVotemarketGovernance {
    function governance() external view returns (address);

    function setRecipient(address account, address recipient) external;
}

interface ILiveBundler is IBundler {
    function LA_POSTE() external view returns (address);
}

interface ILaPoste {
    function sentNonces(uint256 chainId) external view returns (uint256);
}

interface ISafe {
    function getThreshold() external view returns (uint256);
}

interface IERC20Supply is IERC20 {
    function totalSupply() external view returns (uint256);
}

abstract contract Setup is Test {
    string internal constant CHAIN = "Arbitrum One";
    string internal constant RPC_ENV = "ARBITRUM_RPC_URL";

    uint256 internal constant SETTLED_CAMPAIGN = 624;
    uint256 internal constant SETTLED_EPOCH = 1_785_974_400;
    uint256 internal constant UNCLAIMED_CAMPAIGN = 624;
    uint256 internal constant UNCLAIMED_EPOCH = 1_785_369_600;

    address internal constant YLOCKERS_SAFE = 0x4444AAAACDBa5580282365e25b16309Bd770ce4a;
    address internal constant FEE_BURNER = 0xb911Fcce8D5AFCEc73E072653107260bb23C1eE8;
    address internal constant OPERATOR = 0x9cAe00a0f160F0E555db1C2AA5Ed06034E45F9a5;
    address internal constant STRANGER = 0x000000000000000000000000000000000000bEEF;
    address internal constant YEARN_VOTER = 0xF147b8125d2ef93FB6965Db97D6746952a133934;

    address internal constant VOTEMARKET = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;
    address internal constant LEGACY_VOTEMARKET = 0x5e5C922a5Eeab508486eB906ebE7bDFFB05D81e5;
    address internal constant BUNDLER = 0x67346f8b9B7dDA4639600C190DDaEcDc654359c8;
    address internal constant VOTEMARKET_GOVERNANCE = 0xB0552b6860CE5C0202976Db056b5e3Cc4f9CC765;
    address internal constant CURRENT_YEARN_RECIPIENT = YLOCKERS_SAFE;
    address internal constant LA_POSTE = 0xF0000058000021003E4754dCA700C766DE7601C2;
    address internal constant TOKEN_FACTORY = 0x96006425Da428E45c282008b00004a00002B345e;

    // Campaign 624 pays the real LaPoste-wrapped FRAX token on Arbitrum.
    address internal constant P_WFRAX = 0x5660bdD5AD5F4ccD27ECc33f6Ef140079e7E9cb8;
    address internal constant L1_FRAX = 0x04ACaF8D2865c0714F79da09645C13FD2888977f;

    uint256 internal constant DESTINATION_GAS_LIMIT = 1_000_000;
    uint256 internal constant BRIDGE_FEE_BUDGET = 1 ether;
    uint256 internal constant BRIDGE_AMOUNT = 1 ether;

    VMBridger internal bridger;
    VMBridger internal implementation;

    function setUp() public virtual {
        string memory rpcUrl = vm.envOr(RPC_ENV, string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true, "ARBITRUM_RPC_URL is required for fork tests");
            return;
        }

        vm.createSelectFork(rpcUrl);

        vm.label(YLOCKERS_SAFE, "Yearn yLockers Safe");
        vm.label(FEE_BURNER, "Yearn Fee Burner");
        vm.label(OPERATOR, "Observed claim operator");
        vm.label(VOTEMARKET, "VoteMarket");
        vm.label(BUNDLER, "VoteMarket Bundler");
        vm.label(LA_POSTE, "LaPoste");
        vm.label(TOKEN_FACTORY, "TokenFactory");
        vm.label(P_WFRAX, "pWFRAX");

        implementation = new VMBridger();
        bytes memory initializer = abi.encodeCall(
            VMBridger.initialize,
            (YLOCKERS_SAFE, OPERATOR, FEE_BURNER, VOTEMARKET, BUNDLER, DESTINATION_GAS_LIMIT, BRIDGE_FEE_BUDGET)
        );
        bridger = VMBridger(payable(address(new ERC1967Proxy(address(implementation), initializer))));

        vm.label(address(implementation), "VMBridger implementation");
        vm.label(address(bridger), "VMBridger proxy");
    }

    function _configureRecipient() internal {
        _configureRecipient(VOTEMARKET);
    }

    function _configureRecipient(address market) internal {
        vm.prank(VOTEMARKET_GOVERNANCE);
        IVotemarketGovernance(market).setRecipient(YEARN_VOTER, address(bridger));
        assertEq(IVotemarket(market).recipients(YEARN_VOTER), address(bridger));
    }

    function _seedReward(uint256 amount) internal {
        assertGe(IERC20(P_WFRAX).balanceOf(VOTEMARKET), amount);

        vm.prank(VOTEMARKET);
        assertTrue(IERC20(P_WFRAX).transfer(address(bridger), amount));
    }

    function _fundBridger(uint256 amount) internal {
        vm.deal(STRANGER, amount);
        vm.prank(STRANGER);
        (bool funded,) = address(bridger).call{value: amount}("");
        assertTrue(funded);
    }

    function _settledClaims() internal pure returns (VMBridger.Claim[] memory claims) {
        claims = new VMBridger.Claim[](1);
        claims[0] = VMBridger.Claim({campaignId: SETTLED_CAMPAIGN, epoch: SETTLED_EPOCH});
    }

    function _unclaimedInput() internal pure returns (VMBridger.Claim[] memory claims) {
        claims = new VMBridger.Claim[](1);
        claims[0] = VMBridger.Claim({campaignId: UNCLAIMED_CAMPAIGN, epoch: UNCLAIMED_EPOCH});
    }

    function _rewards() internal pure returns (address[] memory rewards) {
        rewards = new address[](1);
        rewards[0] = P_WFRAX;
    }
}
