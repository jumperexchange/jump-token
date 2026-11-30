// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {CctActions} from "../actions/CctActions.sol";

/// @title Timelocks
/// @notice A Safe-controlled OZ `TimelockController`: one Safe is the only proposer, canceller and
///         executor, and nobody holds the timelock's admin role except the timelock itself. Deployed
///         through the deterministic CREATE2 factory, so the address depends only on (Safe, initial
///         delay, salt) and comes out the same on every chain.
library Timelocks {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice Arachnid's deterministic deployment proxy, at this address on every EVM chain. Calldata
    ///         is `salt (32 bytes) || initCode`; it returns the 20-byte address it created.
    address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function _initCode(address safe, uint256 initialDelay) internal pure returns (bytes memory) {
        address[] memory roles = new address[](1);
        roles[0] = safe;
        bytes memory args = abi.encode(initialDelay, roles, roles, address(0));
        // Init code is creation code followed by the ABI-encoded constructor args, never hashed as a key.
        // forge-lint: disable-next-line(encode-packed-collision)
        return abi.encodePacked(type(TimelockController).creationCode, args);
    }

    function _predict(address safe, uint256 initialDelay, bytes32 salt) internal pure returns (address) {
        return VM.computeCreate2Address(salt, keccak256(_initCode(safe, initialDelay)), CREATE2_FACTORY);
    }

    /// @notice Deploys the timelock through the CREATE2 factory and returns its address. Call it only
    ///         inside a broadcast.
    /// @dev Under a broadcast, forge routes `new{salt}` through CREATE2_FACTORY and records a contract
    ///      creation, so `forge script --verify` verifies it. Outside a broadcast, `new{salt}` deploys
    ///      from the calling contract instead; use `_deployOnFork` there.
    function _deploy(address safe, uint256 initialDelay, bytes32 salt) internal returns (address timelock) {
        address[] memory roles = new address[](1);
        roles[0] = safe;
        timelock = address(new TimelockController{salt: salt}(initialDelay, roles, roles, address(0)));
        _requirePredicted(timelock, safe, initialDelay, salt);
    }

    /// @notice Deploys the timelock by calling CREATE2_FACTORY directly, for local fork simulation where
    ///         nothing is broadcast.
    function _deployOnFork(address safe, uint256 initialDelay, bytes32 salt) internal returns (address timelock) {
        // The factory has no ABI: its calldata is the raw salt || initCode.
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, bytes memory ret) = CREATE2_FACTORY.call(abi.encodePacked(salt, _initCode(safe, initialDelay)));
        require(ok && ret.length == 20, "Timelocks: CREATE2 factory call failed");
        timelock = address(bytes20(ret));
        _requirePredicted(timelock, safe, initialDelay, salt);
    }

    function _requirePredicted(address timelock, address safe, uint256 initialDelay, bytes32 salt) private pure {
        require(
            timelock == _predict(safe, initialDelay, salt),
            "Timelocks: deployed address != prediction (outside a broadcast, use _deployOnFork)"
        );
    }

    /// @notice Reverts unless `timelock` is the deployed CREATE2 timelock of (`safe`, `initialDelay`,
    ///         `salt`) and the Safe still holds every operating role.
    /// @dev The address commits to the init code, constructor arguments included, so code at the
    ///      predicted address is our timelock no matter who sent the deploy. A front-run deploy is the
    ///      same contract. Roles can only change through an operation the Safe scheduled. These checks
    ///      catch the Safe losing a role and an open executor, but not an extra proposer, canceller or
    ///      executor: OZ AccessControl roles are not enumerable.
    function _requireConfigured(address timelock, address safe, uint256 initialDelay, bytes32 salt) internal view {
        require(
            timelock == _predict(safe, initialDelay, salt),
            string.concat(
                "Timelocks: ",
                VM.toString(timelock),
                " is not the CREATE2 timelock of Safe ",
                VM.toString(safe),
                " (check the Safe, initial delay and salt)"
            )
        );
        require(timelock.code.length > 0, string.concat("Timelocks: no code at ", VM.toString(timelock)));

        TimelockController tl = TimelockController(payable(timelock));
        require(tl.hasRole(tl.PROPOSER_ROLE(), safe), "Timelocks: Safe lost PROPOSER_ROLE");
        require(tl.hasRole(tl.CANCELLER_ROLE(), safe), "Timelocks: Safe lost CANCELLER_ROLE");
        require(tl.hasRole(tl.EXECUTOR_ROLE(), safe), "Timelocks: Safe lost EXECUTOR_ROLE");
        // address(0) as executor opens executeBatch to anyone.
        require(!tl.hasRole(tl.EXECUTOR_ROLE(), address(0)), "Timelocks: executor role is open to anyone");
        require(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), timelock), "Timelocks: timelock is not its own admin");
    }

    /// @notice Wraps `calls` into `scheduleBatch` + `executeBatch` on `timelock`, for the Safe to run as
    ///         one transaction. Only valid while the delay is 0: the operation is scheduled and executed
    ///         in the same block, so it is never pending on-chain.
    /// @dev `salt` makes the operation id unique; a reused id reverts in `scheduleBatch`.
    function _wrapZeroDelay(address timelock, CctActions.Call[] memory calls, bytes32 salt)
        internal
        view
        returns (CctActions.Call[] memory wrapped, bytes32 operationId)
    {
        TimelockController tl = TimelockController(payable(timelock));
        require(
            tl.getMinDelay() == 0, "Timelocks: delay is not 0; schedule and execute must be separate Safe transactions"
        );
        operationId = _operationId(timelock, calls, salt);
        require(
            !tl.isOperation(operationId),
            string.concat("Timelocks: operation ", VM.toString(operationId), " already exists; use a new salt")
        );
        wrapped = new CctActions.Call[](2);
        wrapped[0] = _scheduleCall(timelock, calls, salt, 0);
        wrapped[1] = _executeCall(timelock, calls, salt);
    }

    /// @notice The timelock's id for the batch `calls` with no predecessor and `salt`.
    function _operationId(address timelock, CctActions.Call[] memory calls, bytes32 salt)
        internal
        pure
        returns (bytes32)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _split(calls);
        return TimelockController(payable(timelock)).hashOperationBatch(targets, values, payloads, bytes32(0), salt);
    }

    /// @notice The `scheduleBatch` call for `calls`, ready after `delay` seconds.
    function _scheduleCall(address timelock, CctActions.Call[] memory calls, bytes32 salt, uint256 delay)
        internal
        pure
        returns (CctActions.Call memory)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _split(calls);
        return CctActions.Call({
            target: timelock,
            value: 0,
            data: abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, bytes32(0), salt, delay))
        });
    }

    /// @notice The `executeBatch` call for `calls`, valid once their scheduled operation is ready.
    function _executeCall(address timelock, CctActions.Call[] memory calls, bytes32 salt)
        internal
        pure
        returns (CctActions.Call memory)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _split(calls);
        return CctActions.Call({
            target: timelock,
            value: 0,
            data: abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, bytes32(0), salt))
        });
    }

    function _split(CctActions.Call[] memory calls)
        private
        pure
        returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads)
    {
        targets = new address[](calls.length);
        values = new uint256[](calls.length);
        payloads = new bytes[](calls.length);
        for (uint256 i = 0; i < calls.length; i++) {
            targets[i] = calls[i].target;
            values[i] = calls[i].value;
            payloads[i] = calls[i].data;
        }
    }
}
