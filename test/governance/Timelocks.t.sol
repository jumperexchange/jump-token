// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";

/// @notice No fork: the CREATE2 prediction must give the live JUMP timelocks' addresses from any build,
///         whatever metadata hash that build compiles into TimelockController.
contract TimelocksTest is Test {
    address internal constant GOV_SAFE = 0xf9c14a3e10a5F31Ad21a64937c32a501C397247B;
    address internal constant GOV_TIMELOCK = 0xD472d7Fa39fD67Aff3fd41946fFcE0566D9457a4;
    address internal constant ADMIN_SAFE = 0x4a57B034319F80bc378d4B4D74c9E8E3bD2BCaa8;
    address internal constant ADMIN_TIMELOCK = 0x4d8b261eB2dC1AB8A1b08488eA466CBA95A1dFeC;

    function test_PredictsTheLiveTimelocks() public pure {
        assertEq(Timelocks._predict(GOV_SAFE, 0, bytes32(0)), GOV_TIMELOCK);
        assertEq(Timelocks._predict(ADMIN_SAFE, 0, bytes32(0)), ADMIN_TIMELOCK);
    }

    function test_CreationCodeDiffersOnlyInTheMetadataHash() public pure {
        bytes memory local = type(TimelockController).creationCode;
        bytes memory pinned = Timelocks._creationCode();
        assertEq(pinned.length, local.length);

        uint256 hashStart = local.length - 43;
        for (uint256 i = 0; i < local.length; i++) {
            if (i >= hashStart && i < hashStart + 32) continue;
            assertEq(pinned[i], local[i]);
        }
        bytes32 embedded;
        assembly ("memory-safe") {
            embedded := mload(add(add(pinned, 32), hashStart))
        }
        assertEq(embedded, Timelocks.DEPLOYED_METADATA_HASH);
    }

    function test_DeployLandsAtThePrediction() public {
        vm.etch(Timelocks.CREATE2_FACTORY, _create2FactoryCode());
        bytes32 salt = keccak256("TimelocksTest");
        address timelock = Timelocks._deploy(ADMIN_SAFE, 0, salt);
        assertEq(timelock, Timelocks._predict(ADMIN_SAFE, 0, salt));
        assertTrue(TimelockController(payable(timelock)).hasRole(keccak256("PROPOSER_ROLE"), ADMIN_SAFE));
    }

    /// @dev Arachnid's deterministic deployment proxy runtime code, as deployed on every EVM chain.
    function _create2FactoryCode() private pure returns (bytes memory) {
        return hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    }
}
