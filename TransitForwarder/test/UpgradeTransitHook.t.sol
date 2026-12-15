// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/proxy/beacon/UpgradeableBeacon.sol";

import "../script/UpgradeTransitHook.s.sol";
import {ITokenMessenger} from "../src/interfaces/ITokenMessenger.sol";
import {IReceiver} from "../src/interfaces/IReceiver.sol";

// FR-C9 / design §4: UpgradeTransitHook.s.sol. Pre-v3 code no longer exists in this tree, so the starting state is
// built from stand-ins that only report the old version(). The sequencing logic is version-driven, which is what
// this suite proves; real v2 -> v3 compatibility is the fork suite's job.

contract ExecutorV2StandIn is TransitExecutor {
    constructor(address u, address t, address o) TransitExecutor(u, t, o) {}

    function version() external pure override returns (uint256) {
        return 2;
    }
}

contract ExecutorV1StandIn is TransitExecutor {
    constructor(address u, address t, address o) TransitExecutor(u, t, o) {}

    function version() external pure override returns (uint256) {
        return 1;
    }
}

contract ForwarderV2StandIn is TransitForwarder {
    constructor(address u, address m, address o, address e, uint32 l, uint32 d) TransitForwarder(u, m, o, e, l, d) {}

    function version() external pure override returns (uint256) {
        return 2;
    }
}

contract FactoryV1StandIn is TransitForwarderFactory {
    function version() external pure override returns (uint256) {
        return 1;
    }
}

// Out-of-range versions, which this sequence never produces.
contract ForwarderV4StandIn is TransitForwarder {
    constructor(address u, address m, address o, address e, uint32 l, uint32 d) TransitForwarder(u, m, o, e, l, d) {}

    function version() external pure override returns (uint256) {
        return 4;
    }
}

contract FactoryV3StandIn is TransitForwarderFactory {
    function version() external pure override returns (uint256) {
        return 3;
    }
}

contract HookScriptHarness is UpgradeTransitHookScript {
    function _isDevEnv() internal pure override returns (bool) {
        return false;
    }
}

contract SeqUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Reads the USDC it mints from Config, so it works once etched at the Config transmitter address.
contract SeqTransmitter is IReceiver {
    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        SeqUSDC(USDC_AVALANCHE_TESTNET)
            .mint(address(uint160(uint256(bytes32(message[152:184])))), uint256(bytes32(message[184:216])));
        return true;
    }
}

contract SeqMessenger is ITokenMessenger {
    uint256 public plainCount;
    uint256 public hookCount;

    function depositForBurn(uint256 amount, uint32, bytes32, address, bytes32, uint256, uint32) external {
        IERC20(USDC_AVALANCHE_TESTNET).transferFrom(msg.sender, address(this), amount);
        plainCount++;
    }

    function depositForBurnWithHook(uint256 amount, uint32, bytes32, address, bytes32, uint256, uint32, bytes calldata)
        external
    {
        IERC20(USDC_AVALANCHE_TESTNET).transferFrom(msg.sender, address(this), amount);
        hookCount++;
    }
}

contract UpgradeTransitHookTest is Test {
    HookScriptHarness script;
    TransitExecutor executor;
    TransitForwarderFactory factory;
    address legacyFwd;
    uint64 nonce;

    address constant ROUTE_SENDER = address(0xBEEF);
    bytes32 constant NEXT_HOP = bytes32(uint256(0xD00D));
    uint256 constant AMOUNT = 1_000_000;

    function setUp() public {
        vm.chainId(CHAIN_AVALANCHE_TESTNET);
        script = new HookScriptHarness();

        // Working mocks at the Config addresses, so the impls the script deploys from Config can actually transit.
        vm.etch(USDC_AVALANCHE_TESTNET, address(new SeqUSDC()).code);
        vm.etch(TRANSMITTER_AVALANCHE_TESTNET, address(new SeqTransmitter()).code);
        vm.etch(MESSENGER_TESTNET_TIER, address(new SeqMessenger()).code);
    }

    /// @dev Build a live system at the given versions, owned by this test (the script's broadcaster).
    function _deploy(uint256 ev, uint256 fv, uint256 cv) internal {
        (address u, address t, address o) = (USDC_AVALANCHE_TESTNET, TRANSMITTER_AVALANCHE_TESTNET, OPERATOR_PROD);
        address execImpl;
        if (ev == 1) execImpl = address(new ExecutorV1StandIn(u, t, o));
        else if (ev == 2) execImpl = address(new ExecutorV2StandIn(u, t, o));
        else execImpl = address(new TransitExecutor(u, t, o));
        executor = TransitExecutor(
            address(new ERC1967Proxy(execImpl, abi.encodeCall(TransitExecutor.initialize, (address(this), address(0)))))
        );

        (address m, address e, uint32 l, uint32 d) =
            (MESSENGER_TESTNET_TIER, address(executor), AVALANCHE_CCTP_DOMAIN, INJECTIVE_CCTP_DOMAIN);
        address fwdImpl;
        if (fv == 2) fwdImpl = address(new ForwarderV2StandIn(u, m, o, e, l, d));
        else if (fv == 4) fwdImpl = address(new ForwarderV4StandIn(u, m, o, e, l, d));
        else fwdImpl = address(new TransitForwarder(u, m, o, e, l, d));

        address factoryImpl;
        if (cv == 1) factoryImpl = address(new FactoryV1StandIn());
        else if (cv == 3) factoryImpl = address(new FactoryV3StandIn());
        else factoryImpl = address(new TransitForwarderFactory());
        factory = TransitForwarderFactory(
            address(new ERC1967Proxy(factoryImpl, abi.encodeCall(TransitForwarderFactory.initialize, (fwdImpl))))
        );
        executor.setFactory(address(factory));

        legacyFwd = factory.createForwarder(ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP);
    }

    function _message(address mintRecipient) internal returns (bytes memory) {
        nonce++;
        return abi.encodePacked(
            abi.encodePacked(uint32(0), uint32(0), AVALANCHE_CCTP_DOMAIN, nonce, bytes32(0), bytes32(0), bytes32(0)),
            abi.encodePacked(
                uint32(0),
                bytes32(uint256(0x5011)),
                bytes32(uint256(uint160(mintRecipient))),
                AMOUNT,
                bytes32(uint256(uint160(ROUTE_SENDER)))
            )
        );
    }

    function _legacyTransit() internal {
        uint256 before = SeqMessenger(MESSENGER_TESTNET_TIER).plainCount();
        vm.prank(OPERATOR_PROD);
        executor.executeTransit(
            _message(legacyFwd), "att", ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP, 0, 2000, bytes32(uint256(1))
        );
        assertEq(SeqMessenger(MESSENGER_TESTNET_TIER).plainCount(), before + 1, "legacy transit must work");
    }

    function _hookTransit() internal {
        bytes memory hookData = abi.encode(address(1), abi.encode("channel-0", "dydx1r", bytes("")));
        address f =
            factory.getForwarderAddressWithHook(ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP, keccak256(hookData));
        uint256 before = SeqMessenger(MESSENGER_TESTNET_TIER).hookCount();
        vm.prank(OPERATOR_PROD);
        executor.executeTransitWithHook(
            _message(f), "att", ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP, hookData, 0, 2000
        );
        assertEq(
            SeqMessenger(MESSENGER_TESTNET_TIER).hookCount(), before + 1, "hook transit must work after the sequence"
        );
    }

    function _assertDone() internal {
        assertEq(executor.version(), 3);
        assertEq(TransitForwarder(payable(UpgradeableBeacon(factory.beacon()).implementation())).version(), 3);
        assertEq(factory.version(), 2);
    }

    /// @dev Deploy at a partial state, prove the legacy path is up there, then finish the sequence from it.
    function _resumeFrom(uint256 ev, uint256 fv, uint256 cv) internal {
        _deploy(ev, fv, cv);
        _legacyTransit();
        script.upgradeSequence(address(executor), address(factory));
        _assertDone();
        _hookTransit();
    }

    function _impls() internal view returns (address e, address f, address c) {
        e = address(uint160(uint256(vm.load(address(executor), ERC1967Utils.IMPLEMENTATION_SLOT))));
        f = UpgradeableBeacon(factory.beacon()).implementation();
        c = address(uint160(uint256(vm.load(address(factory), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    // ── S-H ──

    function test_SH1_FullSequenceFrom221() public {
        _deploy(2, 2, 1);
        _legacyTransit();
        address fwdBefore = legacyFwd;

        script.upgradeSequence(address(executor), address(factory));

        _assertDone();
        assertEq(factory.getForwarderAddress(ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP), fwdBefore);
        _legacyTransit();
        _hookTransit();
    }

    /// @dev Each intermediate state keeps the legacy path up, and the script resumes from it.
    function test_SH2_ResumesFrom321() public {
        _resumeFrom(3, 2, 1);
    }

    function test_SH3_ResumesFrom331() public {
        _resumeFrom(3, 3, 1);
    }

    function test_SH4_RerunIsANoOp() public {
        _deploy(2, 2, 1);
        script.upgradeSequence(address(executor), address(factory));
        (address e, address f, address c) = _impls();

        script.upgradeSequence(address(executor), address(factory));
        (address e2, address f2, address c2) = _impls();
        assertEq(e2, e, "executor must be skipped");
        assertEq(f2, f, "forwarder must be skipped");
        assertEq(c2, c, "factory must be skipped");
    }

    /// @dev Versions outside the before/after pair did not come from this sequence and are refused.
    function test_SH5_ForeignVersionIsRefused() public {
        bytes memory reason = bytes("unexpected versions - expected executor 2|3, forwarder 2|3, factory 1|2");
        _deploy(1, 2, 1);
        vm.expectRevert(reason);
        script.upgradeSequence(address(executor), address(factory));

        _deploy(3, 4, 1);
        vm.expectRevert(reason);
        script.upgradeSequence(address(executor), address(factory));

        _deploy(3, 3, 3);
        vm.expectRevert(reason);
        script.upgradeSequence(address(executor), address(factory));
    }

    /// @dev Without --slow a failed step can be followed by landed ones. Each such mix keeps the legacy path up
    ///      and is finished by a re-run.
    function test_SH8_ResumesFromOutOfOrderPartials() public {
        _resumeFrom(3, 2, 2); // ② failed on-chain, ③ landed
        _resumeFrom(2, 3, 1); // ① failed on-chain, ② landed
    }

    /// @dev 3/2/2 is safe while it lasts: factory v2 refuses hook routes over a pre-v3 beacon, so nobody is handed an
    ///      address to burn to before step ② lands.
    function test_SH7_FactoryAheadOfBeaconRefusesHookRoutes() public {
        _deploy(3, 2, 2);
        vm.expectRevert(TransitForwarderFactory.ForwarderVersionTooLow.selector);
        factory.getForwarderAddressWithHook(ROUTE_SENDER, INJECTIVE_CCTP_DOMAIN, NEXT_HOP, keccak256("hook"));
        _legacyTransit();
    }

    function test_SH6_NonOwnerIsRefusedBeforeAnyChange() public {
        _deploy(2, 2, 1);
        (address e, address f, address c) = _impls();

        vm.prank(address(0xBAD));
        vm.expectRevert(bytes("broadcaster does not own the executor (pass --sender <owner>)"));
        script.upgradeSequence(address(executor), address(factory));

        (address e2, address f2, address c2) = _impls();
        assertTrue(e2 == e && f2 == f && c2 == c, "nothing may change");

        // Same broadcaster, but the factory is owned by someone else.
        factory.transferOwnership(address(0xBAD));
        vm.prank(address(0xBAD));
        factory.acceptOwnership();
        vm.expectRevert(bytes("broadcaster does not own the factory (pass --sender <owner>)"));
        script.upgradeSequence(address(executor), address(factory));
    }

    /// @dev Pre-flight checks both directions of the executor <-> factory link (plan FR-C9 step 0).
    function test_SH9_ExecutorBoundToAnotherFactoryIsRefused() public {
        _deploy(2, 2, 1);
        executor.setFactory(address(0xFAC));
        vm.expectRevert(bytes("executor creates forwarders with a different factory"));
        script.upgradeSequence(address(executor), address(factory));
    }
}
