// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {GeoEscrow} from "../src/GeoEscrow.sol";

/// @notice Deploy GeoEscrow. Baca ORACLE_ADDRESS & ARBITER_ADDRESS dari env (lihat .env.example).
contract GeoEscrowScript is Script {
    function run() external returns (GeoEscrow escrow) {
        address oracleAddr = vm.envAddress("ORACLE_ADDRESS");
        address arbiterAddr = vm.envAddress("ARBITER_ADDRESS");

        vm.startBroadcast();
        escrow = new GeoEscrow(oracleAddr, arbiterAddr);
        vm.stopBroadcast();

        console.log("GeoEscrow deployed at :", address(escrow));
        console.log("Owner (deployer)      :", escrow.owner());
        console.log("Oracle                :", escrow.oracle());
        console.log("Arbiter               :", escrow.arbiter());
        console.log("verifyTimeout (detik) :", escrow.verifyTimeout());
    }
}
