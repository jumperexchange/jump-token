// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OutcomeLog} from "../../src/base/OutcomeLog.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";

/// @notice Deploys a Safe-controlled OZ `TimelockController` through the deterministic CREATE2
///         factory: the Safe is the only proposer, canceller and executor, and the timelock has no
///         external admin. The same (Safe, delay, salt) gives the same address on every chain.
///
/// Idempotent and front-run safe: when the predicted address already has code (deployed earlier, or
/// by anyone else, since the address commits to the constructor arguments), the script verifies it
/// and returns without broadcasting.
///
/// The sender is irrelevant to the address. The script refuses to broadcast from TOKEN_DEPLOYER while
/// its nonce is still 0 on this chain: the token address depends on that nonce. Once the token is
/// deployed there, the deployer key may send the timelock deploy.
///
/// Environment Variables:
///   TOKEN_DEPLOYER     (required) the token deployer key's address; refused as broadcaster at nonce 0
///   TIMELOCK_SAFE      (required) the Safe that will propose and execute
///   TIMELOCK_DELAY     (required) initial min delay in seconds; part of the address
///   TIMELOCK_SALT      (optional) bytes32 CREATE2 salt, default 0x0
///   TIMELOCK_EXPECTED  (optional) address the prediction must equal; pin it so a compiler or input
///                      change cannot silently move the timelock to another address on a new chain
///
///   forge script script/governance/DeployTimelock.s.sol --sig "predict()" --rpc-url <url>
///   forge script script/governance/DeployTimelock.s.sol --rpc-url <url> --account <name> --broadcast
///
/// The deploy is a call to the CREATE2 factory, so `--verify` does not pick it up; verify the timelock
/// separately (docs/operations/verification.md, "Governance timelocks").
contract DeployTimelock is Script {
    function predict() public view returns (address predicted) {
        (address safe, uint256 delay, bytes32 salt) = _inputs();
        predicted = Timelocks._predict(safe, delay, salt);

        console.log("");
        console.log("========================================");
        console.log("Safe-controlled TimelockController (CREATE2)");
        console.log("========================================");
        console.log(string.concat("Safe (proposer/canceller/executor): ", vm.toString(safe)));
        console.log(string.concat("Initial delay (s):                  ", vm.toString(delay)));
        console.log(string.concat("Salt:                               ", vm.toString(salt)));
        console.log(
            string.concat(
                "Init code hash:                     ", vm.toString(keccak256(Timelocks._initCode(safe, delay)))
            )
        );
        console.log(string.concat("Predicted address:                  ", vm.toString(predicted)));

        address expected = vm.envOr("TIMELOCK_EXPECTED", address(0));
        if (expected != address(0)) {
            require(predicted == expected, "DeployTimelock: prediction != TIMELOCK_EXPECTED");
            console.log("Matches TIMELOCK_EXPECTED");
        }
    }

    function run() external returns (address timelock) {
        (address safe, uint256 delay, bytes32 salt) = _inputs();
        address predicted = predict();
        require(Timelocks.CREATE2_FACTORY.code.length > 0, "DeployTimelock: CREATE2 factory not deployed here");
        require(safe.code.length > 0, "DeployTimelock: TIMELOCK_SAFE has no code on this chain");

        if (predicted.code.length > 0) {
            Timelocks._requireConfigured(predicted, safe, delay, salt);
            console.log("Already deployed and verified; nothing to do.");
            return predicted;
        }

        vm.startBroadcast();
        // forge-lint: disable-next-line(unused-return)
        (, address broadcaster,) = vm.readCallers();
        require(
            broadcaster != _tokenDeployer() || vm.getNonce(broadcaster) > 0,
            "DeployTimelock: broadcaster is TOKEN_DEPLOYER at nonce 0; deploy the token first or use another key"
        );
        timelock = Timelocks._deploy(safe, delay, salt);
        vm.stopBroadcast();

        require(timelock == predicted, "DeployTimelock: deployed address != prediction");
        Timelocks._requireConfigured(timelock, safe, delay, salt);
        OutcomeLog._sending("deploy the timelock");
    }

    function _tokenDeployer() internal view virtual returns (address) {
        return vm.envAddress("TOKEN_DEPLOYER");
    }

    function _inputs() internal view virtual returns (address safe, uint256 delay, bytes32 salt) {
        safe = vm.envAddress("TIMELOCK_SAFE");
        delay = vm.envUint("TIMELOCK_DELAY");
        salt = vm.envOr("TIMELOCK_SALT", bytes32(0));
    }
}
