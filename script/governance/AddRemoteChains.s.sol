// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {DeploymentRecorder} from "../utils/DeploymentRecorder.s.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";
import {PoolLanes} from "./PoolLanes.s.sol";
import {SafeTimelockScript} from "./SafeTimelockScript.s.sol";

/// @notice Adds remote chains to a BurnMint pool owned by the Admin timelock: an Admin Safe batch that
///         runs the pool's `applyChainUpdates` through the timelock. Read-only; the batch is dry-run and
///         checked before it is printed.
///
/// Each chain in REMOTE_CHAINS must be a lanes{} key in this chain's project store, with both buckets
/// declared, and its project file must hold `addresses.active.token` and `.tokenPool`. The pool's
/// existing lanes must match lanes{} exactly; the batch only adds lanes, never replaces one.
///
/// `batch()` builds the next step for the timelock's current delay: one Safe transaction (schedule and
/// execute) at a 0 delay; otherwise `scheduleBatch` first, then, once the delay has passed, a rerun
/// builds `executeBatch`. `simulate()` runs every remaining step on the fork and checks the lanes.
///
/// Environment Variables:
///   TOKEN                (required) the CrossChainToken
///   TOKEN_POOL           (required) its BurnMintTokenPool, owned by ADMIN_TIMELOCK
///   ADMIN_SAFE           (required) the Admin Safe
///   ADMIN_TIMELOCK       (required) its CREATE2 timelock
///   REMOTE_CHAINS        (required) comma-separated lanes{} keys to add, e.g. ethereum-mainnet-arbitrum-1
///   ADMIN_TIMELOCK_SALT  (optional) the Admin timelock's CREATE2 salt, default 0x0
///   ADMIN_SAFE_NONCE     (optional) build the batch for a later Admin Safe nonce than the current one
///   OPERATION_SALT       (optional) the timelock operation salt; change it only to repeat an executed batch
///   OPERATION_ID         (optional) the operation the batch must build; set it to the id the schedule run
///                        printed, so a lanes{} edit before the execute run is refused, not scheduled anew
///
///   forge script script/governance/AddRemoteChains.s.sol --sig "simulate()" --rpc-url <url>
///   forge script script/governance/AddRemoteChains.s.sol --sig "batch()" --rpc-url <url>
contract AddRemoteChains is SafeTimelockScript, PoolLanes {
    bytes32 internal constant DEFAULT_OPERATION_SALT = keccak256("JUMP add remote chains: Admin timelock");
    uint256 internal constant MIN_SAFE_THRESHOLD = 2;

    enum Step {
        ScheduleAndExecute,
        Schedule,
        Execute
    }

    struct Inputs {
        CrossChainToken token;
        BurnMintTokenPool pool;
        address adminSafe;
        address adminTimelock;
        bytes32 adminTimelockSalt;
        string[] remoteChains;
        bytes32 operationSalt;
        bytes32 expectedOperationId;
    }

    struct Plan {
        ExpectedLane[] adds;
        CctActions.Call[] calls;
        bytes32 operationId;
        Step step;
    }

    function batch() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        Plan memory plan = _plan(p);

        uint256 snapshotId = vm.snapshotState();
        _land(p, plan);
        _checkAfter(p, plan);
        require(vm.revertToState(snapshotId), "batch: could not restore the fork after the dry run");

        (string memory batchName, string memory action) = _describe(plan.step);
        safeTxHash = _review(
            batchName,
            action,
            ISafe(p.adminSafe),
            vm.envOr("ADMIN_SAFE_NONCE", ISafe(p.adminSafe).nonce()),
            _safeCalls(p, plan, plan.step),
            "ADMIN_SAFE_NONCE"
        );
        console.log(string.concat("Timelock operation: ", vm.toString(plan.operationId)));
        if (plan.step == Step.Schedule) {
            console.log(
                string.concat(
                    "Once it is ready, rerun batch() with OPERATION_ID=", vm.toString(plan.operationId), " to execute"
                )
            );
        }
    }

    function simulate() external {
        Inputs memory p = _inputs();
        Plan memory plan = _plan(p);
        uint256 supply = p.token.totalSupply();

        _land(p, plan);

        _checkAfter(p, plan);
        require(p.token.totalSupply() == supply, "simulate: total supply changed");
        console.log(string.concat("Pool lanes after the batch: ", vm.toString(p.pool.getSupportedChains().length)));
        console.log("Simulation OK: the Admin Safe batch executed through the timelock; lanes verified.");
    }

    // ---------------------------------------------------------------- plan

    function _plan(Inputs memory p) internal view returns (Plan memory plan) {
        _checkGovernance(p);
        ExpectedLane[] memory expected = _expectedLanes();
        plan.adds = _selectAdds(expected, p.remoteChains);
        _checkBefore(p, expected, plan.adds);
        plan.calls = CctActions._applyChainUpdates(address(p.pool), new uint64[](0), _chainUpdates(plan.adds));
        plan.operationId = Timelocks._operationId(p.adminTimelock, plan.calls, p.operationSalt);
        require(
            p.expectedOperationId == bytes32(0) || plan.operationId == p.expectedOperationId,
            string.concat(
                "timelock: this batch is operation ",
                vm.toString(plan.operationId),
                ", not OPERATION_ID ",
                vm.toString(p.expectedOperationId),
                "; lanes{}, REMOTE_CHAINS or OPERATION_SALT changed since it was scheduled"
            )
        );
        plan.step = _nextStep(p, plan.operationId);
    }

    function _chainUpdates(ExpectedLane[] memory adds) internal pure returns (TokenPool.ChainUpdate[] memory u) {
        u = new TokenPool.ChainUpdate[](adds.length);
        for (uint256 i = 0; i < adds.length; i++) {
            ExpectedLane memory e = adds[i];
            bytes[] memory remotePools = new bytes[](1);
            remotePools[0] = abi.encode(e.remotePool);
            u[i] = TokenPool.ChainUpdate({
                remoteChainSelector: e.selector,
                remotePoolAddresses: remotePools,
                remoteTokenAddress: abi.encode(e.remoteToken),
                outboundRateLimiterConfig: _bucket(e.outboundCapacity, e.outboundRate),
                inboundRateLimiterConfig: _bucket(e.inboundCapacity, e.inboundRate)
            });
        }
    }

    function _bucket(uint256 capacity, uint256 rate) private pure returns (RateLimiter.Config memory) {
        return RateLimiter.Config({isEnabled: true, capacity: uint128(capacity), rate: uint128(rate)});
    }

    /// @dev An operation scheduled earlier (at any delay) is executed rather than scheduled again.
    function _nextStep(Inputs memory p, bytes32 operationId) internal view returns (Step) {
        TimelockController tl = TimelockController(payable(p.adminTimelock));
        string memory op = string.concat("timelock: operation ", vm.toString(operationId));
        require(
            !tl.isOperationDone(operationId),
            string.concat(op, " was already executed; set a new OPERATION_SALT to send the same batch again")
        );
        if (tl.isOperationReady(operationId)) return Step.Execute;
        require(
            !tl.isOperation(operationId),
            string.concat(op, " is scheduled and becomes ready at ", vm.toString(tl.getTimestamp(operationId)))
        );
        return tl.getMinDelay() == 0 ? Step.ScheduleAndExecute : Step.Schedule;
    }

    function _safeCalls(Inputs memory p, Plan memory plan, Step step)
        internal
        view
        returns (CctActions.Call[] memory out)
    {
        if (step == Step.ScheduleAndExecute) {
            (out,) = Timelocks._wrapZeroDelay(p.adminTimelock, plan.calls, p.operationSalt);
            return out;
        }
        out = new CctActions.Call[](1);
        if (step == Step.Schedule) {
            uint256 delay = TimelockController(payable(p.adminTimelock)).getMinDelay();
            out[0] = Timelocks._scheduleCall(p.adminTimelock, plan.calls, p.operationSalt, delay);
        } else {
            out[0] = Timelocks._executeCall(p.adminTimelock, plan.calls, p.operationSalt);
        }
    }

    function _describe(Step step) internal pure returns (string memory batchName, string memory action) {
        if (step == Step.ScheduleAndExecute) {
            return ("jump-add-remote-chains", "add the remote chains to the pool through the Admin timelock");
        }
        if (step == Step.Schedule) {
            return (
                "jump-add-remote-chains-schedule",
                "schedule adding the remote chains in the Admin timelock; rerun batch() once it is ready"
            );
        }
        return ("jump-add-remote-chains-execute", "execute the scheduled Admin timelock operation");
    }

    /// @dev Runs every remaining step through the real Admin Safe, waiting out the delay on the fork.
    function _land(Inputs memory p, Plan memory plan) internal {
        TimelockController tl = TimelockController(payable(p.adminTimelock));
        _execOnFork(ISafe(p.adminSafe), _safeCalls(p, plan, plan.step));
        if (plan.step == Step.Schedule) {
            vm.warp(tl.getTimestamp(plan.operationId));
            _execOnFork(ISafe(p.adminSafe), _safeCalls(p, plan, Step.Execute));
        }
        require(tl.isOperationDone(plan.operationId), "land: the timelock operation is not done");
    }

    // ---------------------------------------------------------------- state checks

    function _checkGovernance(Inputs memory p) internal view {
        require(ISafe(p.adminSafe).getThreshold() >= MIN_SAFE_THRESHOLD, "safes: ADMIN_SAFE threshold is below 2");
        Timelocks._requireConfigured(p.adminTimelock, p.adminSafe, 0, p.adminTimelockSalt);
        string memory typeAndVersion = string.concat("BurnMintTokenPool ", DeploymentRecorder.POOL_VERSION);
        require(
            keccak256(bytes(p.pool.typeAndVersion())) == keccak256(bytes(typeAndVersion)),
            string.concat("pool: typeAndVersion is not ", typeAndVersion)
        );
        require(address(p.pool.getToken()) == address(p.token), "pool: not the pool of TOKEN");
        require(p.pool.owner() == p.adminTimelock, "pool: owner is not ADMIN_TIMELOCK");
        require(_pendingOwner(p.pool) == address(0), "pool: an ownership transfer is pending");
    }

    function _selectAdds(ExpectedLane[] memory expected, string[] memory names)
        internal
        view
        returns (ExpectedLane[] memory adds)
    {
        require(names.length > 0, "REMOTE_CHAINS is empty");
        adds = new ExpectedLane[](names.length);
        for (uint256 i = 0; i < names.length; i++) {
            for (uint256 j = 0; j < i; j++) {
                require(!_same(names[i], names[j]), string.concat("REMOTE_CHAINS lists ", names[i], " twice"));
            }
            adds[i] = _declaredLane(expected, names[i]);
            _requireUsable(adds[i]);
        }
    }

    function _declaredLane(ExpectedLane[] memory expected, string memory name)
        private
        pure
        returns (ExpectedLane memory)
    {
        for (uint256 i = 0; i < expected.length; i++) {
            if (_same(expected[i].name, name)) return expected[i];
        }
        revert(string.concat("lanes: ", name, " is not in lanes{}; declare it with make add-lane first"));
    }

    /// @dev Every lane already on the pool is declared and matches; none of `adds` is on the pool yet.
    function _checkBefore(Inputs memory p, ExpectedLane[] memory expected, ExpectedLane[] memory adds) internal view {
        _checkConfiguredLanes(p, expected);
        for (uint256 i = 0; i < adds.length; i++) {
            require(
                !p.pool.isSupportedChain(adds[i].selector),
                string.concat(_laneLabel(adds[i]), " is already configured; this script only adds lanes")
            );
        }
    }

    function _checkAfter(Inputs memory p, Plan memory plan) internal view {
        _checkConfiguredLanes(p, _expectedLanes());
        for (uint256 i = 0; i < plan.adds.length; i++) {
            require(
                p.pool.isSupportedChain(plan.adds[i].selector),
                string.concat(_laneLabel(plan.adds[i]), " was not added")
            );
        }
        require(p.pool.owner() == p.adminTimelock, "final: pool owner is not ADMIN_TIMELOCK");
    }

    function _checkConfiguredLanes(Inputs memory p, ExpectedLane[] memory expected) private view {
        _requireOnlyDeclaredLanes(p.pool, expected);
        for (uint256 i = 0; i < expected.length; i++) {
            if (p.pool.isSupportedChain(expected[i].selector)) _checkLane(p.pool, address(p.token), expected[i]);
        }
    }

    function _same(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function _inputs() internal view virtual returns (Inputs memory p) {
        p.token = CrossChainToken(vm.envAddress("TOKEN"));
        p.pool = BurnMintTokenPool(vm.envAddress("TOKEN_POOL"));
        p.adminSafe = vm.envAddress("ADMIN_SAFE");
        p.adminTimelock = vm.envAddress("ADMIN_TIMELOCK");
        p.adminTimelockSalt = vm.envOr("ADMIN_TIMELOCK_SALT", bytes32(0));
        p.remoteChains = vm.envString("REMOTE_CHAINS", ",");
        p.operationSalt = vm.envOr("OPERATION_SALT", DEFAULT_OPERATION_SALT);
        p.expectedOperationId = vm.envOr("OPERATION_ID", bytes32(0));
    }
}
