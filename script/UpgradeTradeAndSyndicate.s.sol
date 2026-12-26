// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {JuvantiaPaymentRegistry} from "../src/JuvantiaPaymentRegistry.sol";
import {JuvantiaRevenueDistributor} from "../src/JuvantiaRevenueDistributor.sol";
import {JuvantiaTradeHub} from "../src/JuvantiaTradeHub.sol";
import {Syndicate} from "../src/community/Syndicate.sol";
import {SyndicateFactory} from "../src/community/SyndicateFactory.sol";

/// @notice Owner-authorized UUPS upgrade for open-ended TradeHub orders and vote-governed Syndicate limits/spending.
/// Simulates by default. Pass --broadcast --account <name> only when explicitly authorized and funded.
contract UpgradeTradeAndSyndicate is Script {
    function run() external {
        address euroToken = vm.envAddress("EURO_TOKEN_ADDRESS");
        address registryProxy = vm.envAddress("PAYMENT_REGISTRY_ADDRESS");
        address revenueProxy = vm.envAddress("REVENUE_DISTRIBUTOR_ADDRESS");
        address tradeProxy = vm.envAddress("TRADE_HUB_ADDRESS");
        address syndicateFactoryProxy = vm.envAddress("SYNDICATE_FACTORY_ADDRESS");

        vm.startBroadcast();

        JuvantiaPaymentRegistry newRegistryImpl = new JuvantiaPaymentRegistry();
        UUPSUpgradeable(registryProxy).upgradeToAndCall(address(newRegistryImpl), "");

        JuvantiaRevenueDistributor newRevenueImpl = new JuvantiaRevenueDistributor();
        UUPSUpgradeable(revenueProxy).upgradeToAndCall(address(newRevenueImpl), "");

        JuvantiaTradeHub newTradeImpl = new JuvantiaTradeHub();
        UUPSUpgradeable(tradeProxy).upgradeToAndCall(address(newTradeImpl), "");

        Syndicate newSyndicateImpl = new Syndicate();
        SyndicateFactory newSyndicateFactoryImpl =
            new SyndicateFactory(address(newSyndicateImpl), euroToken, revenueProxy);
        UUPSUpgradeable(syndicateFactoryProxy).upgradeToAndCall(address(newSyndicateFactoryImpl), "");

        vm.stopBroadcast();

        console.log("newRegistryImpl:", address(newRegistryImpl));
        console.log("newRevenueImpl:", address(newRevenueImpl));
        console.log("newTradeImpl:", address(newTradeImpl));
        console.log("newSyndicateImpl:", address(newSyndicateImpl));
        console.log("newSyndicateFactoryImpl:", address(newSyndicateFactoryImpl));
    }
}
