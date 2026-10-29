// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {TokenAdminRegistry} from "@chainlink/contracts-ccip/contracts/tokenAdminRegistry/TokenAdminRegistry.sol";
import {IPoolV2} from "@chainlink/contracts-ccip/contracts/interfaces/IPoolV2.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {HelperConfig} from "../HelperConfig.s.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";
import {SafeTimelockScript} from "./SafeTimelockScript.s.sol";

/// @notice Puts a token's deployed and configured BurnMint pool into service under the governance
///         timelocks (0 delay), in two Safe transactions per chain:
///
///         `gov`   - Governance Safe, through its timelock: grantMintAndBurnRoles(pool),
///                   registerAdminViaGetCCIPAdmin(token), acceptAdminRole(token), setPool(token, pool)
///         `admin` - Admin Safe, through its timelock: pool.acceptOwnership()
///
///         Before either, the pool deployer configures the pool's lanes and rate limits, sets
///         rateLimitAdmin to the Admin Safe and calls transferOwnership(ADMIN_TIMELOCK). Both batches
///         check that state, run on the fork, check the end state, and only then print the Safe
///         transaction and write its Transaction Builder batch. The two are independent and may land
///         in either order. Nothing here broadcasts. `simulate` executes both through the real Safes
///         on the fork (owner approvals pranked) and checks the end state.
///
/// Environment Variables:
///   TOKEN                (required) the CrossChainToken; the Governance timelock is its admin and CCIP admin
///   TOKEN_POOL           (required) its BurnMintTokenPool, owned by TOKEN_DEPLOYER
///   TOKEN_DEPLOYER       (required) the pool's current owner
///   GOV_SAFE             (required) the Governance Safe
///   GOV_TIMELOCK         (required) its CREATE2 timelock, 0 delay
///   ADMIN_SAFE           (required) the Admin Safe, also the pool's rate-limit admin
///   ADMIN_TIMELOCK       (required) its CREATE2 timelock, 0 delay
///   GOV_TIMELOCK_SALT    (optional) the Governance timelock's CREATE2 salt, default 0x0
///   ADMIN_TIMELOCK_SALT  (optional) the Admin timelock's CREATE2 salt, default 0x0
///   GOV_SAFE_NONCE       (optional) build `gov` for a later Governance Safe nonce than the current one
///   ADMIN_SAFE_NONCE     (optional) build `admin` for a later Admin Safe nonce than the current one
///
///   forge script script/governance/ActivateCcip.s.sol --sig "simulate()" --rpc-url <url>
///   forge script script/governance/ActivateCcip.s.sol --sig "gov()" --rpc-url <url>
///   forge script script/governance/ActivateCcip.s.sol --sig "admin()" --rpc-url <url>
contract ActivateCcip is SafeTimelockScript {
    bytes32 internal constant GOV_SALT = keccak256("JUMP CCIP activation: Governance timelock");
    bytes32 internal constant ADMIN_SALT = keccak256("JUMP CCIP activation: Admin timelock");
    string internal constant POOL_TYPE_AND_VERSION = "BurnMintTokenPool 2.0.0";

    struct Inputs {
        CrossChainToken token;
        BurnMintTokenPool pool;
        address tokenDeployer;
        address govSafe;
        address govTimelock;
        address adminSafe;
        address adminTimelock;
        TokenAdminRegistry tar;
        address registryModule;
        address router;
        address rmnProxy;
    }

    function gov() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelocks(p);
        _checkPool(p);
        _checkBeforeGov(p);
        (CctActions.Call[] memory wrapped,) = Timelocks._wrapZeroDelay(p.govTimelock, _govCalls(p), GOV_SALT);

        uint256 snapshotId = vm.snapshotState();
        _execOnFork(ISafe(p.govSafe), wrapped);
        _checkAfterGov(p);
        require(vm.revertToState(snapshotId), "gov: could not restore the fork after the dry run");

        safeTxHash = _review(
            "jump-ccip-gov",
            "register the token and enable its pool through the Governance timelock",
            ISafe(p.govSafe),
            vm.envOr("GOV_SAFE_NONCE", ISafe(p.govSafe).nonce()),
            wrapped,
            "GOV_SAFE_NONCE"
        );
    }

    function admin() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelocks(p);
        _checkPool(p);
        require(p.pool.owner() == p.tokenDeployer, "admin: TOKEN_DEPLOYER is not the pool owner");
        (CctActions.Call[] memory wrapped,) =
            Timelocks._wrapZeroDelay(p.adminTimelock, CctActions._acceptOwnership(address(p.pool)), ADMIN_SALT);

        uint256 snapshotId = vm.snapshotState();
        _execOnFork(ISafe(p.adminSafe), wrapped);
        _checkAfterAdmin(p);
        require(vm.revertToState(snapshotId), "admin: could not restore the fork after the dry run");

        safeTxHash = _review(
            "jump-ccip-admin",
            "accept the pool ownership through the Admin timelock",
            ISafe(p.adminSafe),
            vm.envOr("ADMIN_SAFE_NONCE", ISafe(p.adminSafe).nonce()),
            wrapped,
            "ADMIN_SAFE_NONCE"
        );
    }

    function simulate() external {
        Inputs memory p = _inputs();
        uint256 supply = p.token.totalSupply();
        _checkTimelocks(p);
        _checkPool(p);
        _checkBeforeGov(p);

        (CctActions.Call[] memory govWrapped, bytes32 govOp) =
            Timelocks._wrapZeroDelay(p.govTimelock, _govCalls(p), GOV_SALT);
        _execOnFork(ISafe(p.govSafe), govWrapped);
        (CctActions.Call[] memory adminWrapped, bytes32 adminOp) =
            Timelocks._wrapZeroDelay(p.adminTimelock, CctActions._acceptOwnership(address(p.pool)), ADMIN_SALT);
        _execOnFork(ISafe(p.adminSafe), adminWrapped);

        _checkAfterGov(p);
        _checkAfterAdmin(p);
        _checkPool(p);
        require(TimelockController(payable(p.govTimelock)).isOperationDone(govOp), "simulate: gov operation not done");
        require(
            TimelockController(payable(p.adminTimelock)).isOperationDone(adminOp), "simulate: admin operation not done"
        );
        require(p.token.totalSupply() == supply, "simulate: total supply changed");
        console.log("Simulation OK: both Safe transactions executed; end state verified.");
    }

    // ---------------------------------------------------------------- calls

    function _govCalls(Inputs memory p) internal pure returns (CctActions.Call[] memory calls) {
        calls = new CctActions.Call[](1);
        calls[0] = CctActions.Call({
            target: address(p.token),
            value: 0,
            data: abi.encodeCall(CrossChainToken.grantMintAndBurnRoles, (address(p.pool)))
        });
        calls = CctActions._concat(
            calls, CctActions._registerAndAcceptAdminViaGetCCIPAdmin(p.registryModule, address(p.tar), address(p.token))
        );
        calls = CctActions._concat(calls, CctActions._setPool(address(p.tar), address(p.token), address(p.pool)));
    }

    // ---------------------------------------------------------------- state checks

    function _checkTimelocks(Inputs memory p) internal view {
        Timelocks._requireConfigured(p.govTimelock, p.govSafe, 0, vm.envOr("GOV_TIMELOCK_SALT", bytes32(0)));
        Timelocks._requireConfigured(p.adminTimelock, p.adminSafe, 0, vm.envOr("ADMIN_TIMELOCK_SALT", bytes32(0)));
    }

    /// @dev The pool as the deployer must leave it: wired to this chain's CCIP contracts, every lane
    ///      rate-limited both ways for the same token address, no fee, no hooks, no faster-than-finality,
    ///      and the Admin Safe as rate-limit admin.
    function _checkPool(Inputs memory p) internal view {
        BurnMintTokenPool pool = p.pool;
        require(
            keccak256(bytes(pool.typeAndVersion())) == keccak256(bytes(POOL_TYPE_AND_VERSION)),
            string.concat("pool: typeAndVersion is not ", POOL_TYPE_AND_VERSION)
        );
        require(address(pool.getToken()) == address(p.token), "pool: not the pool of TOKEN");
        require(pool.getTokenDecimals() == p.token.decimals(), "pool: decimals differ from the token");
        require(pool.getRmnProxy() == p.rmnProxy, "pool: RMN proxy is not this chain's");
        (address router, address rateLimitAdmin, address feeAdmin) = pool.getDynamicConfig();
        require(router == p.router, "pool: router is not this chain's");
        require(rateLimitAdmin == p.adminSafe, "pool: rateLimitAdmin is not ADMIN_SAFE");
        require(feeAdmin == address(0), "pool: feeAdmin is set");
        require(address(pool.getAdvancedPoolHooks()) == address(0), "pool: advanced pool hooks are set");
        require(pool.getAllowedFinalityConfig() == bytes4(0), "pool: faster-than-finality is allowed");

        uint64[] memory remotes = pool.getSupportedChains();
        require(remotes.length > 0, "pool: no lanes configured");
        for (uint256 i = 0; i < remotes.length; i++) {
            _checkLane(p, remotes[i]);
        }
    }

    function _checkLane(Inputs memory p, uint64 remote) internal view {
        string memory lane = string.concat("pool: lane ", vm.toString(remote));
        require(
            keccak256(p.pool.getRemoteToken(remote)) == keccak256(abi.encode(address(p.token))),
            string.concat(lane, " remote token is not TOKEN's address")
        );
        require(p.pool.getRemotePools(remote).length == 1, string.concat(lane, " needs exactly one remote pool"));
        (RateLimiter.TokenBucket memory outbound, RateLimiter.TokenBucket memory inbound) =
            p.pool.getCurrentRateLimiterState(remote, false);
        require(_limited(outbound), string.concat(lane, " outbound rate limit is off"));
        require(_limited(inbound), string.concat(lane, " inbound rate limit is off"));
        IPoolV2.TokenTransferFeeConfig memory fee =
            p.pool.getTokenTransferFeeConfig(address(p.token), remote, bytes4(0), "");
        require(!fee.isEnabled, string.concat(lane, " has a token transfer fee"));
        console.log(
            string.concat(
                lane,
                ": remote pool ",
                vm.toString(p.pool.getRemotePools(remote)[0]),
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

    function _limited(RateLimiter.TokenBucket memory b) private pure returns (bool) {
        return b.isEnabled && b.capacity > 0 && b.rate > 0;
    }

    function _checkBeforeGov(Inputs memory p) internal view {
        CrossChainToken t = p.token;
        require(t.defaultAdmin() == p.govTimelock, "gov: GOV_TIMELOCK is not the token admin");
        require(t.getCCIPAdmin() == p.govTimelock, "gov: GOV_TIMELOCK is not the CCIP admin");
        require(t.hasRole(t.BURN_MINT_ADMIN_ROLE(), p.govTimelock), "gov: GOV_TIMELOCK lacks BURN_MINT_ADMIN");
        require(
            !t.hasRole(t.MINTER_ROLE(), address(p.pool)) && !t.hasRole(t.BURNER_ROLE(), address(p.pool)),
            "gov: the pool already holds MINTER_ROLE or BURNER_ROLE"
        );
        TokenAdminRegistry.TokenConfig memory c = p.tar.getTokenConfig(address(t));
        require(
            c.administrator == address(0) && c.pendingAdministrator == address(0) && c.tokenPool == address(0),
            "gov: TOKEN is already in the TokenAdminRegistry"
        );
    }

    function _checkAfterGov(Inputs memory p) internal view {
        CrossChainToken t = p.token;
        TokenAdminRegistry.TokenConfig memory c = p.tar.getTokenConfig(address(t));
        require(c.administrator == p.govTimelock, "final: registry admin is not GOV_TIMELOCK");
        require(c.pendingAdministrator == address(0), "final: a registry admin transfer is pending");
        require(c.tokenPool == address(p.pool), "final: registry pool is not TOKEN_POOL");
        require(p.pool.isSupportedToken(address(t)), "final: pool does not support TOKEN");
        require(
            t.hasRole(t.MINTER_ROLE(), address(p.pool)) && t.hasRole(t.BURNER_ROLE(), address(p.pool)),
            "final: the pool cannot mint and burn"
        );
        _requireCannotMintOrBurn(t, p.tokenDeployer, "TOKEN_DEPLOYER");
        _requireCannotMintOrBurn(t, p.govSafe, "GOV_SAFE");
        _requireCannotMintOrBurn(t, p.govTimelock, "GOV_TIMELOCK");
        _requireCannotMintOrBurn(t, p.adminSafe, "ADMIN_SAFE");
        _requireCannotMintOrBurn(t, p.adminTimelock, "ADMIN_TIMELOCK");
    }

    function _checkAfterAdmin(Inputs memory p) internal view {
        require(p.pool.owner() == p.adminTimelock, "final: pool owner is not ADMIN_TIMELOCK");
    }

    function _requireCannotMintOrBurn(CrossChainToken t, address account, string memory who) internal view {
        require(
            !t.hasRole(t.MINTER_ROLE(), account) && !t.hasRole(t.BURNER_ROLE(), account),
            string.concat("final: ", who, " holds MINTER_ROLE or BURNER_ROLE")
        );
    }

    function _inputs() internal virtual returns (Inputs memory p) {
        p.token = CrossChainToken(vm.envAddress("TOKEN"));
        p.pool = BurnMintTokenPool(vm.envAddress("TOKEN_POOL"));
        p.tokenDeployer = vm.envAddress("TOKEN_DEPLOYER");
        p.govSafe = vm.envAddress("GOV_SAFE");
        p.govTimelock = vm.envAddress("GOV_TIMELOCK");
        p.adminSafe = vm.envAddress("ADMIN_SAFE");
        p.adminTimelock = vm.envAddress("ADMIN_TIMELOCK");
        _addChainConfig(p);
    }

    function _addChainConfig(Inputs memory p) internal {
        HelperConfig.NetworkConfig memory config = new HelperConfig().getNetworkConfig(block.chainid);
        p.tar = TokenAdminRegistry(config.tokenAdminRegistry);
        p.registryModule = config.registryModuleOwnerCustom;
        p.router = config.router;
        p.rmnProxy = config.rmnProxy;
        require(
            address(p.tar) != address(0) && p.registryModule != address(0) && p.router != address(0)
                && p.rmnProxy != address(0),
            "this chain's config lacks a TokenAdminRegistry, RegistryModuleOwnerCustom, router or RMN proxy"
        );
    }
}
