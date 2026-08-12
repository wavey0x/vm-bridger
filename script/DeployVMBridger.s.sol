// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Script} from "forge-std/Script.sol";

import {VMBridger} from "../src/VMBridger.sol";

contract DeployVMBridger is Script {
    address internal constant YLOCKERS_SAFE = 0x4444AAAACDBa5580282365e25b16309Bd770ce4a;
    address internal constant FEE_BURNER = 0xb911Fcce8D5AFCEc73E072653107260bb23C1eE8;
    address internal constant VOTEMARKET = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;
    address internal constant BUNDLER = 0x67346f8b9B7dDA4639600C190DDaEcDc654359c8;
    uint256 internal constant DESTINATION_GAS_LIMIT = 1_000_000;
    uint256 internal constant BRIDGE_FEE_BUDGET = 1 ether;

    function run() external returns (VMBridger bridger, VMBridger implementation) {
        address owner = vm.envOr("OWNER", YLOCKERS_SAFE);
        address initialExecutor = vm.envAddress("OPERATOR");
        address l1Recipient = vm.envOr("L1_RECIPIENT", FEE_BURNER);
        uint256 destinationGasLimit = vm.envOr("DESTINATION_GAS_LIMIT", DESTINATION_GAS_LIMIT);
        uint256 bridgeFeeBudget = vm.envOr("BRIDGE_FEE_BUDGET", BRIDGE_FEE_BUDGET);

        vm.startBroadcast();
        implementation = new VMBridger();
        bytes memory initializer = abi.encodeCall(
            VMBridger.initialize,
            (owner, initialExecutor, l1Recipient, VOTEMARKET, BUNDLER, destinationGasLimit, bridgeFeeBudget)
        );
        ERC1967Proxy proxy = new ERC1967Proxy(address(implementation), initializer);
        vm.stopBroadcast();

        bridger = VMBridger(payable(address(proxy)));
    }
}
