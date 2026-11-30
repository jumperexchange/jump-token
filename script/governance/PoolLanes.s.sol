// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {IPoolV2} from "@chainlink/contracts-ccip/contracts/interfaces/IPoolV2.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {LanePolicySource} from "../utils/LanePolicySource.s.sol";
import {RegistryWriter} from "../../src/utils/RegistryWriter.sol";

/// @notice The governance scripts' view of a pool's lanes: the lanes{} of this chain's project store,
///         each joined with its remote's active token and pool, and the checks that a lane on the pool
///         matches its declaration exactly.
abstract contract PoolLanes is LanePolicySource {
    struct ExpectedLane {
        string name;
        uint64 selector;
        address remotePool;
        address remoteToken;
        uint256 outboundCapacity;
        uint256 outboundRate;
        uint256 inboundCapacity;
        uint256 inboundRate;
    }

    /// @dev The lanes{} of this chain's project store. Remote addresses and limits are read here but
    ///      required only by `_requireUsable`, on the lanes a script checks or adds, so a declared lane
    ///      whose remote is not deployed yet does not block the others.
    function _expectedLanes() internal view virtual returns (ExpectedLane[] memory lanes) {
        (bool found, string memory name,) = _findLocalChainConfig();
        require(found, "lanes: no config/chains file for this chain id");
        string memory json = _localProjectJson(name);
        require(vm.keyExistsJson(json, ".lanes"), "lanes: the project store has no lanes{}");
        string[] memory keys = vm.parseJsonKeys(json, ".lanes");
        lanes = new ExpectedLane[](keys.length);
        for (uint256 i = 0; i < keys.length; i++) {
            lanes[i] = _expectedLane(json, keys[i]);
        }
    }

    function _expectedLane(string memory json, string memory key) internal view returns (ExpectedLane memory e) {
        string memory path = string.concat(".lanes.", key);
        e.name = key;
        e.selector = uint64(vm.parseJsonUint(json, string.concat(path, ".remoteSelector")));
        uint64 configSelector = uint64(vm.parseJsonUint(_remoteConfigJson(key), ".chainSelector"));
        require(
            e.selector == configSelector,
            string.concat(
                "lanes: ",
                key,
                " remoteSelector ",
                vm.toString(e.selector),
                " is not config/chains/",
                key,
                ".json's chainSelector ",
                vm.toString(configSelector)
            )
        );
        // A non-EVM (base58) value reads as address(0); `_requireUsable` names the family instead.
        e.remotePool = RegistryWriter._read(key, "tokenPool");
        e.remoteToken = RegistryWriter._read(key, "token");
        (e.outboundCapacity, e.outboundRate) = _declaredBucket(json, path);
        (e.inboundCapacity, e.inboundRate) = _declaredBucket(json, string.concat(path, ".inbound"));
    }

    /// @dev `make add-lane` refuses a remote without a config file, so a lanes{} key always has one.
    function _remoteConfigJson(string memory key) private view returns (string memory) {
        string memory path = string.concat(vm.projectRoot(), "/config/chains/", key, ".json");
        require(vm.exists(path), string.concat("lanes: ", key, " has no config/chains/", key, ".json"));
        return vm.readFile(path);
    }

    /// @dev The remote is an EVM chain with a recorded token and pool, and the lane declares both
    ///      buckets, so a missing `inbound` never reads as "no limit". Lanes without a config file
    ///      (test fixtures) count as EVM.
    function _requireUsable(ExpectedLane memory e) internal view {
        string memory path = string.concat(vm.projectRoot(), "/config/chains/", e.name, ".json");
        if (vm.exists(path)) {
            string memory json = vm.readFile(path);
            string memory family =
                vm.keyExistsJson(json, ".chainFamily") ? vm.parseJsonString(json, ".chainFamily") : "evm";
            require(
                keccak256(bytes(family)) == keccak256("evm"),
                string.concat("lanes: ", e.name, " is a ", family, " chain; these scripts check EVM remotes only")
            );
        }
        require(e.remotePool != address(0), string.concat("lanes: ", e.name, " has no addresses.active.tokenPool"));
        require(e.remoteToken != address(0), string.concat("lanes: ", e.name, " has no addresses.active.token"));
        require(
            e.outboundCapacity > 0 && e.outboundRate > 0 && e.inboundCapacity > 0 && e.inboundRate > 0,
            string.concat("lanes: ", e.name, " must declare a non-zero outbound and inbound capacity and rate")
        );
    }

    function _isDeclared(ExpectedLane[] memory expected, uint64 selector) internal pure returns (bool) {
        for (uint256 i = 0; i < expected.length; i++) {
            if (expected[i].selector == selector) return true;
        }
        return false;
    }

    function _requireOnlyDeclaredLanes(BurnMintTokenPool pool, ExpectedLane[] memory expected) internal view {
        uint64[] memory remotes = pool.getSupportedChains();
        for (uint256 i = 0; i < remotes.length; i++) {
            require(
                _isDeclared(expected, remotes[i]),
                string.concat("pool: lane ", vm.toString(remotes[i]), " is not declared in lanes{}")
            );
        }
    }

    function _laneLabel(ExpectedLane memory e) internal pure returns (string memory) {
        return string.concat("pool: lane ", e.name, " (", vm.toString(e.selector), ")");
    }

    /// @dev The lane on `pool` is exactly `e`: one remote pool, the remote token, both buckets as
    ///      declared, no faster-than-finality bucket and no transfer fee.
    function _checkLane(BurnMintTokenPool pool, address token, ExpectedLane memory e) internal view {
        string memory lane = _laneLabel(e);
        require(pool.isSupportedChain(e.selector), string.concat(lane, " is declared but not configured"));
        _requireUsable(e);
        require(
            keccak256(pool.getRemoteToken(e.selector)) == keccak256(abi.encode(e.remoteToken)),
            string.concat(lane, " remote token is not ", vm.toString(e.remoteToken))
        );
        bytes[] memory remotePools = pool.getRemotePools(e.selector);
        require(
            remotePools.length == 1 && keccak256(remotePools[0]) == keccak256(abi.encode(e.remotePool)),
            string.concat(lane, " remote pool is not ", vm.toString(e.remotePool))
        );
        (RateLimiter.TokenBucket memory outbound, RateLimiter.TokenBucket memory inbound) =
            pool.getCurrentRateLimiterState(e.selector, false);
        _requireBucket(outbound, e.outboundCapacity, e.outboundRate, string.concat(lane, " outbound"));
        _requireBucket(inbound, e.inboundCapacity, e.inboundRate, string.concat(lane, " inbound"));
        (RateLimiter.TokenBucket memory fastOut, RateLimiter.TokenBucket memory fastIn) =
            pool.getCurrentRateLimiterState(e.selector, true);
        require(!fastOut.isEnabled && !fastIn.isEnabled, string.concat(lane, " has a faster-than-finality bucket"));
        IPoolV2.TokenTransferFeeConfig memory fee = pool.getTokenTransferFeeConfig(token, e.selector, bytes4(0), "");
        require(!fee.isEnabled, string.concat(lane, " has a token transfer fee"));
        console.log(
            string.concat(
                lane,
                ": remote pool ",
                vm.toString(e.remotePool),
                ", outbound ",
                vm.toString(outbound.capacity),
                " @ ",
                vm.toString(outbound.rate),
                "/s, inbound ",
                vm.toString(inbound.capacity),
                " @ ",
                vm.toString(inbound.rate),
                "/s"
            )
        );
    }

    function _requireBucket(RateLimiter.TokenBucket memory b, uint256 capacity, uint256 rate, string memory what)
        private
        pure
    {
        require(
            b.isEnabled && b.capacity == capacity && b.rate == rate,
            string.concat(what, " limit is not lanes{}'s ", vm.toString(capacity), " @ ", vm.toString(rate), "/s")
        );
    }

    /// @dev Ownable2Step has no pendingOwner getter: s_pendingOwner is slot 0, s_owner slot 1.
    function _pendingOwner(BurnMintTokenPool pool) internal view returns (address) {
        require(
            address(uint160(uint256(vm.load(address(pool), bytes32(uint256(1)))))) == pool.owner(),
            "pool: storage slot 1 is not owner(); the Ownable2Step layout changed"
        );
        return address(uint160(uint256(vm.load(address(pool), bytes32(0)))));
    }
}
