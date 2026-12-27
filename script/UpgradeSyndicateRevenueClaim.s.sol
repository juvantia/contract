// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Syndicate} from "../src/community/Syndicate.sol";
import {SyndicateFactory} from "../src/community/SyndicateFactory.sol";

/// @notice Owner-authorized UUPS upgrade of SyndicateFactory with Syndicate.claimDeviceRevenue support.
/// Simulates by default. Pass --broadcast --account <name> only when explicitly authorized and funded.
contract UpgradeSyndicateRevenueClaim is Script {
    function run() external {
        address euroToken = vm.envAddress("EURO_TOKEN_ADDRESS");
        address revenueProxy = vm.envAddress("REVENUE_DISTRIBUTOR_ADDRESS");
        address syndicateFactoryProxy = vm.envAddress("SYNDICATE_FACTORY_ADDRESS");

        vm.startBroadcast();

        Syndicate newSyndicateImpl = new Syndicate();
        SyndicateFactory newSyndicateFactoryImpl =
            new SyndicateFactory(address(newSyndicateImpl), euroToken, revenueProxy);
        UUPSUpgradeable(syndicateFactoryProxy).upgradeToAndCall(address(newSyndicateFactoryImpl), "");

        vm.stopBroadcast();

        console.log("newSyndicateImpl:", address(newSyndicateImpl));
        console.log("newSyndicateFactoryImpl:", address(newSyndicateFactoryImpl));
    }
}
