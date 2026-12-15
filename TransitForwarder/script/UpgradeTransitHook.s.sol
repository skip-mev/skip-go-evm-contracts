// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./BaseScript.sol";

import {TransitForwarderFactory} from "../src/TransitForwarderFactory.sol";
import {TransitExecutor} from "../src/TransitExecutor.sol";

/// @notice Hook-route upgrade: ① executor v3 → ② forwarder beacon v3 → ③ factory v2.
/// @dev Each step skips when its version() is already done, so re-run after any partial failure. Always broadcast with
///      --slow (else a failed step does not stop the later ones), and pass --sender <owner> even for a dry run.
contract UpgradeTransitHookScript is BaseScript {
    uint256 internal constant EXECUTOR_TARGET = 3;
    uint256 internal constant FORWARDER_TARGET = 3;
    uint256 internal constant FACTORY_TARGET = 2;

    /// @dev Any route the current impl accepts. Its predicted address must survive the factory upgrade.
    address internal constant SAMPLE_SENDER = address(0x5A3B1E);
    bytes32 internal constant SAMPLE_RECIPIENT = bytes32(uint256(0x5A3B1E));

    function run() public {
        upgradeSequence(_executorProxy(), vm.envAddress("TRANSIT_FORWARDER_FACTORY_PROXY"));
    }

    /// @dev Proxies as arguments rather than env, so tests drive it directly. msg.sender is the broadcaster.
    function upgradeSequence(address executorProxy, address factoryProxy) public {
        address broadcaster = msg.sender;
        TransitExecutor exec = TransitExecutor(executorProxy);
        TransitForwarderFactory factory = TransitForwarderFactory(factoryProxy);

        // ── 0. pre-flight: a failure here must cost nothing ──
        _assertIsProxy(executorProxy, "TRANSIT_EXECUTOR_PROXY");
        _assertIsProxy(factoryProxy, "TRANSIT_FORWARDER_FACTORY_PROXY");
        require(factory.executor() == executorProxy, "factory answers to a different executor");
        require(exec.factory() == factoryProxy, "executor creates forwarders with a different factory");
        require(exec.owner() == broadcaster, "broadcaster does not own the executor (pass --sender <owner>)");
        require(factory.owner() == broadcaster, "broadcaster does not own the factory (pass --sender <owner>)");

        (uint256 ev, uint256 fv, uint256 cv) = _versions(exec, factoryProxy);
        _assertResumableState(ev, fv, cv);
        _assertExecutorImmutablesMatch(_liveImplOf(executorProxy));
        _assertTransitImmutablesMatch(_liveForwarderImpl(factoryProxy), executorProxy);
        address beacon = factory.beacon();
        if (cv < FACTORY_TARGET) _assertFactoryUpgradeKeepsAddressSpace(factoryProxy, beacon);

        bytes32 initCodeHashBefore = factory.beaconInitCodeHash();
        address sampleBefore = factory.getForwarderAddress(SAMPLE_SENDER, INJECTIVE_CCTP_DOMAIN, SAMPLE_RECIPIENT);

        address newFwd;
        vm.startBroadcast(broadcaster);

        // ── ① executor ──
        if (ev < EXECUTOR_TARGET) {
            TransitExecutor newExec = _deployTransitExecutorImpl();
            exec.upgradeToAndCall(address(newExec), "");
            console2.log("[1] executor upgraded, new impl:", address(newExec));
        } else {
            console2.log("[1] executor already v3 - skipped");
        }

        // ── ② forwarder beacon ──
        if (fv < FORWARDER_TARGET) {
            newFwd = address(_deployTransitForwarderImpl(executorProxy));
            factory.upgradeForwarderImplementation(newFwd);
            console2.log("[2] forwarder beacon upgraded, new impl:", newFwd);
        } else {
            console2.log("[2] forwarder already v3 - skipped");
        }

        // ── ③ factory ──
        if (cv < FACTORY_TARGET) {
            TransitForwarderFactory newFactory = new TransitForwarderFactory();
            factory.upgradeToAndCall(address(newFactory), "");
            console2.log("[3] factory upgraded, new impl:", address(newFactory));
        } else {
            console2.log("[3] factory already v2 - skipped");
        }

        vm.stopBroadcast();

        // Post-conditions. The run is simulated as a whole before anything is sent, so a failure here sends nothing.
        (ev, fv, cv) = _versions(exec, factoryProxy);
        require(ev == EXECUTOR_TARGET && fv == FORWARDER_TARGET && cv == FACTORY_TARGET, "not at 3/3/2");
        require(exec.owner() == broadcaster && exec.factory() == factoryProxy, "executor state moved");
        if (newFwd != address(0)) {
            require(_liveForwarderImpl(factoryProxy) == newFwd, "new forwarder impl not installed");
        }
        require(factory.beacon() == beacon, "beacon moved");
        require(factory.beaconInitCodeHash() == initCodeHashBefore, "beaconInitCodeHash moved");
        require(factory.executor() == executorProxy, "factory executor moved");
        require(
            factory.getForwarderAddress(SAMPLE_SENDER, INJECTIVE_CCTP_DOMAIN, SAMPLE_RECIPIENT) == sampleBefore,
            "legacy address space moved"
        );
        console2.log("done: executor/forwarder/factory = 3/3/2");
    }

    function _versions(TransitExecutor exec, address factoryProxy)
        internal
        view
        returns (uint256 ev, uint256 fv, uint256 cv)
    {
        ev = exec.version();
        fv = TransitForwarder(payable(_liveForwarderImpl(factoryProxy))).version();
        cv = TransitForwarderFactory(factoryProxy).version();
    }

    /// @dev Any mix of before/after per component: without --slow a failed step can be followed by landed ones
    ///      (e.g. 3/2/2), and every such mix keeps the legacy path up and is finished by re-running in order.
    function _assertResumableState(uint256 ev, uint256 fv, uint256 cv) internal pure {
        bool ok = (ev == EXECUTOR_TARGET - 1 || ev == EXECUTOR_TARGET)
            && (fv == FORWARDER_TARGET - 1 || fv == FORWARDER_TARGET)
            && (cv == FACTORY_TARGET - 1 || cv == FACTORY_TARGET);
        require(ok, "unexpected versions - expected executor 2|3, forwarder 2|3, factory 1|2");
    }
}
