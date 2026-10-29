// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";
import {SafeTimelockScript} from "./SafeTimelockScript.s.sol";

/// @notice Moves a CrossChainToken's admin authority from the Treasury Safe to the Governance Safe's
///         timelock (0 delay) in two Safe transactions:
///
///         1. `begin`  - Treasury Safe: beginDefaultAdminTransfer(govTimelock),
///                       grantRole(BURN_MINT_ADMIN_ROLE, govTimelock), setCCIPAdmin(govTimelock)
///         2. `accept` - Governance Safe, through the timelock (scheduleBatch + executeBatch in one
///                       Safe transaction): acceptDefaultAdminTransfer(),
///                       revokeRole(BURN_MINT_ADMIN_ROLE, treasury)
///
///         Nothing here broadcasts. `begin` and `accept` check the live state, print the exact Safe
///         transaction with its hashes for the signers to compare against their device, and write a
///         Transaction Builder batch. Both require GOV_TIMELOCK deployed on-chain with a 0 delay, and
///         both Safes to be v1.5.0. Neither the Treasury Safe nor TOKEN_DEPLOYER may hold a mint or
///         burn role. `accept` runs its batch on the fork and checks the end state before printing it.
///         `simulate` executes both Safe transactions on the fork through the real Safes (owner
///         approvals pranked) and checks the end state; it deploys the timelock on the fork if needed.
///
///         `accept` can be built before `begin` lands: it then executes `begin` on the local fork first.
///         On-chain, `accept` must land in a later block than `begin` (AccessControlDefaultAdminRules
///         requires the schedule to have passed, even with a 0 delay); it reverts otherwise and can be
///         resubmitted.
///
/// Environment Variables:
///   TOKEN                (required) the CrossChainToken
///   TREASURY_SAFE        (required) current admin
///   GOV_SAFE             (required) the Governance Safe
///   GOV_TIMELOCK         (required) its CREATE2 timelock, deployed with 0 initial delay
///   TOKEN_DEPLOYER       (required) the token deployer, which must hold no mint or burn role
///   GOV_TIMELOCK_SALT    (optional) the timelock's CREATE2 salt, default 0x0
///   TREASURY_SAFE_NONCE  (optional) build `begin` for a later Treasury Safe nonce than the current one
///   GOV_SAFE_NONCE       (optional) build `accept` for a later Governance Safe nonce than the current one
///
///   forge script script/governance/MigrateTokenAdmin.s.sol --sig "simulate()" --rpc-url <url>
///   forge script script/governance/MigrateTokenAdmin.s.sol --sig "begin()" --rpc-url <url>
///   forge script script/governance/MigrateTokenAdmin.s.sol --sig "accept()" --rpc-url <url>
contract MigrateTokenAdmin is SafeTimelockScript {
    bytes32 internal constant ACCEPT_SALT = keccak256("JUMP token admin: Treasury Safe -> Governance timelock");

    struct Inputs {
        CrossChainToken token;
        address treasury;
        address govSafe;
        address govTimelock;
        address tokenDeployer;
    }

    function begin() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelock(p);
        _checkBeforeBegin(p);
        safeTxHash = _review(
            "jump-gov-begin",
            "begin the token admin transfer to the Governance timelock",
            ISafe(p.treasury),
            vm.envOr("TREASURY_SAFE_NONCE", ISafe(p.treasury).nonce()),
            _beginCalls(p),
            "TREASURY_SAFE_NONCE"
        );
    }

    function accept() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelock(p);
        _ensureBegun(p);
        _checkBeforeAccept(p);
        (CctActions.Call[] memory wrapped,) = Timelocks._wrapZeroDelay(p.govTimelock, _acceptCalls(p), ACCEPT_SALT);
        _checkAcceptOutcome(p, wrapped);
        safeTxHash = _review(
            "jump-gov-accept",
            "accept the token admin transfer through the Governance timelock",
            ISafe(p.govSafe),
            vm.envOr("GOV_SAFE_NONCE", ISafe(p.govSafe).nonce()),
            wrapped,
            "GOV_SAFE_NONCE"
        );
    }

    function simulate() external {
        Inputs memory p = _inputs();
        uint256 supply = p.token.totalSupply();
        uint256 treasuryBalance = p.token.balanceOf(p.treasury);

        _ensureTimelock(p);
        _checkTimelock(p);
        _ensureBegun(p);
        _checkBeforeAccept(p);
        (CctActions.Call[] memory wrapped, bytes32 operationId) =
            Timelocks._wrapZeroDelay(p.govTimelock, _acceptCalls(p), ACCEPT_SALT);
        _execOnFork(ISafe(p.govSafe), wrapped);

        _checkFinal(p);
        require(
            TimelockController(payable(p.govTimelock)).isOperationDone(operationId),
            "simulate: timelock operation not done"
        );
        require(p.token.totalSupply() == supply, "simulate: total supply changed");
        // forge-lint: disable-next-line(incorrect-strict-equality)
        require(p.token.balanceOf(p.treasury) == treasuryBalance, "simulate: treasury balance changed");
        console.log("Simulation OK: both Safe transactions executed; end state verified.");
    }

    // ---------------------------------------------------------------- calls

    function _beginCalls(Inputs memory p) internal view returns (CctActions.Call[] memory calls) {
        calls = new CctActions.Call[](3);
        calls[0] = _call(p, abi.encodeCall(p.token.beginDefaultAdminTransfer, (p.govTimelock)));
        calls[1] = _call(p, abi.encodeCall(p.token.grantRole, (p.token.BURN_MINT_ADMIN_ROLE(), p.govTimelock)));
        calls[2] = _call(p, abi.encodeCall(p.token.setCCIPAdmin, (p.govTimelock)));
    }

    function _acceptCalls(Inputs memory p) internal view returns (CctActions.Call[] memory calls) {
        calls = new CctActions.Call[](2);
        calls[0] = _call(p, abi.encodeCall(p.token.acceptDefaultAdminTransfer, ()));
        calls[1] = _call(p, abi.encodeCall(p.token.revokeRole, (p.token.BURN_MINT_ADMIN_ROLE(), p.treasury)));
    }

    function _call(Inputs memory p, bytes memory data) private pure returns (CctActions.Call memory) {
        return CctActions.Call({target: address(p.token), value: 0, data: data});
    }

    // ---------------------------------------------------------------- state checks

    function _checkTimelock(Inputs memory p) internal view {
        require(
            p.govTimelock.code.length > 0,
            "GOV_TIMELOCK is not deployed on this chain: run DeployTimelock first (simulate() deploys it on the fork)"
        );
        Timelocks._requireConfigured(p.govTimelock, p.govSafe, 0, vm.envOr("GOV_TIMELOCK_SALT", bytes32(0)));
        require(
            TimelockController(payable(p.govTimelock)).getMinDelay() == 0,
            "GOV_TIMELOCK delay is not 0: accept needs schedule and execute in one Safe transaction"
        );
    }

    function _checkBeforeBegin(Inputs memory p) internal view {
        require(p.treasury.code.length > 0 && p.govSafe.code.length > 0, "Safe without code on this chain");
        _requireSafe150(ISafe(p.govSafe));
        _requireCannotMintOrBurn(p.token, p.treasury, "begin: TREASURY_SAFE");
        _requireCannotMintOrBurn(p.token, p.tokenDeployer, "begin: TOKEN_DEPLOYER");
        require(
            !p.token.hasRole(p.token.BURN_MINT_ADMIN_ROLE(), p.tokenDeployer),
            "begin: TOKEN_DEPLOYER holds BURN_MINT_ADMIN"
        );
        require(p.token.defaultAdmin() == p.treasury, "begin: TREASURY_SAFE is not the token admin");
        (address pending,) = p.token.pendingDefaultAdmin();
        require(pending == address(0), "begin: an admin transfer is already pending");
        require(p.token.defaultAdminDelay() == 0, "begin: token admin delay is not 0");
        (, uint48 delayChangeAt) = p.token.pendingDefaultAdminDelay();
        require(delayChangeAt == 0, "begin: a token admin delay change is pending");
        require(p.token.hasRole(p.token.BURN_MINT_ADMIN_ROLE(), p.treasury), "begin: treasury lacks BURN_MINT_ADMIN");
        require(p.token.getCCIPAdmin() == p.treasury, "begin: TREASURY_SAFE is not the CCIP admin");
    }

    function _checkBeforeAccept(Inputs memory p) internal view {
        (address pending, uint48 schedule) = p.token.pendingDefaultAdmin();
        require(pending == p.govTimelock, "accept: GOV_TIMELOCK is not the pending admin");
        // Mirrors the token's own acceptance rule (schedule strictly in the past).
        // forge-lint: disable-next-line(block-timestamp)
        require(schedule < block.timestamp, "accept: must land in a later block than begin");
        require(p.token.defaultAdmin() == p.treasury, "accept: TREASURY_SAFE is not the token admin");
        require(
            p.token.hasRole(p.token.BURN_MINT_ADMIN_ROLE(), p.govTimelock), "accept: timelock lacks BURN_MINT_ADMIN"
        );
        require(p.token.getCCIPAdmin() == p.govTimelock, "accept: GOV_TIMELOCK is not the CCIP admin");
    }

    function _checkFinal(Inputs memory p) internal view {
        CrossChainToken t = p.token;
        require(t.defaultAdmin() == p.govTimelock, "final: admin is not GOV_TIMELOCK");
        (address pending, uint48 schedule) = t.pendingDefaultAdmin();
        require(pending == address(0) && schedule == 0, "final: an admin transfer is still pending");
        require(t.getCCIPAdmin() == p.govTimelock, "final: CCIP admin is not GOV_TIMELOCK");
        require(t.hasRole(t.BURN_MINT_ADMIN_ROLE(), p.govTimelock), "final: timelock lacks BURN_MINT_ADMIN");
        require(!t.hasRole(t.BURN_MINT_ADMIN_ROLE(), p.treasury), "final: treasury kept BURN_MINT_ADMIN");
        require(!t.hasRole(t.DEFAULT_ADMIN_ROLE(), p.treasury), "final: treasury kept DEFAULT_ADMIN");
        require(!t.hasRole(t.BURN_MINT_ADMIN_ROLE(), p.tokenDeployer), "final: TOKEN_DEPLOYER holds BURN_MINT_ADMIN");
        _requireCannotMintOrBurn(t, p.treasury, "final: TREASURY_SAFE");
        _requireCannotMintOrBurn(t, p.tokenDeployer, "final: TOKEN_DEPLOYER");
    }

    /// @dev Revoking BURN_MINT_ADMIN_ROLE does not take back MINTER_ROLE or BURNER_ROLE it granted.
    function _requireCannotMintOrBurn(CrossChainToken t, address account, string memory who) internal view {
        require(
            !t.hasRole(t.MINTER_ROLE(), account) && !t.hasRole(t.BURNER_ROLE(), account),
            string.concat(who, " holds MINTER_ROLE or BURNER_ROLE")
        );
    }

    /// @dev Runs the accept batch on the fork, checks the end state, and restores the fork, so the
    ///      batch is printed only when executing it leaves the Governance timelock as the only admin.
    function _checkAcceptOutcome(Inputs memory p, CctActions.Call[] memory wrapped) internal {
        uint256 snapshotId = vm.snapshotState();
        _execOnFork(ISafe(p.govSafe), wrapped);
        _checkFinal(p);
        require(vm.revertToState(snapshotId), "accept: could not restore the fork after the dry run");
    }

    // ---------------------------------------------------------------- Safe transaction

    /// @dev On a fork where the timelock is not deployed yet, deploys it locally through the CREATE2
    ///      factory. The address is fixed by the init code, so the batches built against it stay valid.
    function _ensureTimelock(Inputs memory p) internal {
        if (p.govTimelock.code.length > 0) return;
        console.log("GOV_TIMELOCK is not deployed: deploying it on the local fork (nothing is sent).");
        bytes32 salt = vm.envOr("GOV_TIMELOCK_SALT", bytes32(0));
        require(
            Timelocks._deployOnFork(p.govSafe, 0, salt) == p.govTimelock,
            "GOV_TIMELOCK is not the CREATE2 address of GOV_SAFE and salt"
        );
    }

    /// @dev On a fork where `begin` has not landed, executes it through the Treasury Safe. Then, if the
    ///      transfer schedule has not passed yet (begin landed in the latest block), moves one block on:
    ///      the real `accept` lands in a later block, so it is built and checked against that state.
    function _ensureBegun(Inputs memory p) internal {
        (address pending,) = p.token.pendingDefaultAdmin();
        if (pending != p.govTimelock) {
            console.log("begin is not on-chain: executing it on the local fork first (nothing is sent).");
            _checkBeforeBegin(p);
            _execOnFork(ISafe(p.treasury), _beginCalls(p));
        }
        (, uint48 schedule) = p.token.pendingDefaultAdmin();
        // forge-lint: disable-next-line(block-timestamp)
        if (schedule >= block.timestamp) {
            vm.roll(block.number + 1);
            vm.warp(block.timestamp + 12);
        }
    }

    function _inputs() internal view virtual returns (Inputs memory p) {
        p.token = CrossChainToken(vm.envAddress("TOKEN"));
        p.treasury = vm.envAddress("TREASURY_SAFE");
        p.govSafe = vm.envAddress("GOV_SAFE");
        p.govTimelock = vm.envAddress("GOV_TIMELOCK");
        p.tokenDeployer = vm.envAddress("TOKEN_DEPLOYER");
    }
}
