// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {JuvantiaTradeHub} from "../src/JuvantiaTradeHub.sol";

/// @notice Owner-authorized UUPS upgrade adding on-chain `orderMinFill` and `orderAllOrNothing` enforcement.
/// Simulates by default. Pass --broadcast --account <name> only when explicitly authorized and funded.
contract UpgradeTradeHubOrderRules is Script {
    function run() external {
        address tradeProxy = vm.envAddress("TRADE_HUB_ADDRESS");

        vm.startBroadcast();

        JuvantiaTradeHub newTradeImpl = new JuvantiaTradeHub();
        UUPSUpgradeable(tradeProxy).upgradeToAndCall(address(newTradeImpl), "");

        vm.stopBroadcast();

        console.log("newTradeImpl:", address(newTradeImpl));
    }
}
