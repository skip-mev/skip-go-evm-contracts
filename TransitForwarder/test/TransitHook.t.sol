// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "openzeppelin-contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BeaconProxy} from "openzeppelin-contracts/proxy/beacon/BeaconProxy.sol";
import {Initializable} from "openzeppelin-contracts/proxy/utils/Initializable.sol";
import {Create2} from "openzeppelin-contracts/utils/Create2.sol";

import {TransitForwarder} from "../src/TransitForwarder.sol";
import {TransitForwarderFactory} from "../src/TransitForwarderFactory.sol";
import {TransitExecutor} from "../src/TransitExecutor.sol";
import {ITransitForwarder} from "../src/interfaces/ITransitForwarder.sol";
import {ITransitForwarderFactory} from "../src/interfaces/ITransitForwarderFactory.sol";
import {ITransitExecutor} from "../src/interfaces/ITransitExecutor.sol";
import {ITokenMessenger} from "../src/interfaces/ITokenMessenger.sol";
import {IReceiver} from "../src/interfaces/IReceiver.sol";

// Hook-route suite (transit-forwarder-hookdata design §6). Own mock set, per this repo's one-set-per-file convention.

Vm constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

/// @dev forge 1.x cheatcode missing from this repo's pinned forge-std Vm interface.
interface IGasSnapshot {
    function snapshotGasLastCall(string calldata name) external returns (uint256);
}

/// @dev Re-enters `target` once, as `caller`, from inside a callback — to reach a nonReentrant guard past its
///      access gate.
abstract contract Reenters {
    address private _target;
    address private _caller;
    bytes private _data;

    function setReentry(address target, address caller, bytes calldata data) external {
        (_target, _caller, _data) = (target, caller, data);
    }

    function _reenter() internal {
        address t = _target;
        if (t == address(0)) return;
        _target = address(0);
        VM.prank(_caller);
        (bool ok, bytes memory ret) = t.call(_data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockTransmitter is IReceiver, Reenters {
    enum Mode {
        Normal,
        Fail, // receiveMessage returns false
        Short, // mints one unit less than the message says
        Zero // mints nothing
    }

    MockUSDC public immutable usdc;
    mapping(bytes32 => bool) public usedNonce;
    Mode public mode;

    constructor(MockUSDC _usdc) {
        usdc = _usdc;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        _reenter();
        if (mode == Mode.Fail) return false;
        bytes32 nonce = bytes32(uint256(uint64(bytes8(message[12:20]))));
        if (usedNonce[nonce]) return false;
        usedNonce[nonce] = true;
        bytes32 mintRecipient = bytes32(message[152:184]);
        uint256 amount = uint256(bytes32(message[184:216]));
        if (mode == Mode.Short) amount -= 1;
        if (mode == Mode.Zero) amount = 0;
        if (amount > 0) usdc.mint(address(uint160(uint256(mintRecipient))), amount);
        return true;
    }
}

/// @dev Records both burn variants so a test can assert which one ran and with what.
contract MockHookMessenger is ITokenMessenger, Reenters {
    IERC20 public immutable usdc;
    uint256 public plainCount;
    uint256 public hookCount;
    uint256 public lastAmount;
    uint32 public lastDomain;
    bytes32 public lastMintRecipient;
    address public lastBurnToken;
    bytes32 public lastDestinationCaller;
    uint256 public lastMaxFee;
    uint32 public lastMinFinality;
    bytes public lastHookData;

    constructor(IERC20 _usdc) {
        usdc = _usdc;
    }

    function depositForBurn(uint256 amount, uint32 d, bytes32 r, address t, bytes32 c, uint256 f, uint32 m) external {
        _record(amount, d, r, t, c, f, m);
        plainCount++;
    }

    function depositForBurnWithHook(
        uint256 amount,
        uint32 d,
        bytes32 r,
        address t,
        bytes32 c,
        uint256 f,
        uint32 m,
        bytes calldata hookData
    ) external {
        _reenter();
        _record(amount, d, r, t, c, f, m);
        lastHookData = hookData;
        hookCount++;
    }

    function _record(uint256 amount, uint32 d, bytes32 r, address t, bytes32 c, uint256 f, uint32 m) private {
        require(usdc.transferFrom(msg.sender, address(this), amount), "transferFrom failed");
        lastAmount = amount;
        lastDomain = d;
        lastMintRecipient = r;
        lastBurnToken = t;
        lastDestinationCaller = c;
        lastMaxFee = f;
        lastMinFinality = m;
    }
}

/// @dev Reports the pre-hook forwarder version, for the beacon rollback floor.
contract ForwarderV2Rollback is TransitForwarder {
    constructor(address u, address m, address o, address e, uint32 l, uint32 d) TransitForwarder(u, m, o, e, l, d) {}

    function version() external pure override returns (uint256) {
        return 2;
    }
}

contract TransitHookTest is Test {
    MockUSDC usdc;
    MockTransmitter transmitter;
    MockHookMessenger messenger;
    TransitExecutor executor;
    TransitForwarderFactory factory;
    TransitForwarder legacyFwd;

    address operator = address(0xA11CE);
    address routeSender = address(0xBEEF);

    uint32 constant LOCAL_DOMAIN = 9;
    uint32 constant DEST_DOMAIN = 3;
    uint32 constant OTHER_DEST_DOMAIN = 4;
    uint256 constant AMOUNT = 1_000_000;
    uint256 constant MAX_FEE = 500;
    uint32 constant FINALITY = 2000;
    bytes32 constant DEST_CALLER = bytes32(uint256(0xCA11E5));

    /// @dev Stands in for the InboundForwarder on Injective: the hook route's mintRecipient AND destinationCaller.
    bytes32 constant INBOUND = bytes32(uint256(uint160(address(0x1B0F))));
    bytes32 constant LEGACY_NEXT_HOP = bytes32(uint256(uint160(address(0xD00D))));

    bytes hookData;
    bytes32 hookHash;

    event TransitForwarderDeployedWithHook(
        address indexed forwarder,
        address indexed sender,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        bytes32 hookDataHash
    );
    event TransitCompletedWithHook(
        bytes32 indexed sourceNonce, uint256 minted, uint256 maxFee, uint32 minFinalityThreshold, bytes32 hookDataHash
    );

    function setUp() public {
        usdc = new MockUSDC();
        transmitter = new MockTransmitter(usdc);
        messenger = new MockHookMessenger(usdc);

        TransitExecutor executorImpl = new TransitExecutor(address(usdc), address(transmitter), operator);
        executor = TransitExecutor(
            address(
                new ERC1967Proxy(
                    address(executorImpl), abi.encodeCall(TransitExecutor.initialize, (address(this), address(0)))
                )
            )
        );
        TransitForwarder fwdImpl = new TransitForwarder(
            address(usdc), address(messenger), operator, address(executor), LOCAL_DOMAIN, DEST_DOMAIN
        );
        TransitForwarderFactory factoryImpl = new TransitForwarderFactory();
        factory = TransitForwarderFactory(
            address(
                new ERC1967Proxy(
                    address(factoryImpl), abi.encodeCall(TransitForwarderFactory.initialize, (address(fwdImpl)))
                )
            )
        );
        executor.setFactory(address(factory));

        legacyFwd = TransitForwarder(payable(factory.createForwarder(routeSender, DEST_DOMAIN, LEGACY_NEXT_HOP)));

        // InboundForwarder._decodeHook shape: abi.encode(address relayer, abi.encode(channel, receiver, memo)).
        hookData = abi.encode(address(0x7E1A7), abi.encode("channel-0", "dydx1receiver", bytes("")));
        hookHash = keccak256(hookData);
    }

    // ── helpers ──

    function _message(bytes32 nonce, address mintRecipient, uint256 amount) internal view returns (bytes memory) {
        bytes memory header = abi.encodePacked(
            uint32(0), uint32(1), LOCAL_DOMAIN, uint64(uint256(nonce)), bytes32(uint256(0xCC72)), bytes32(0), bytes32(0)
        );
        bytes memory body = abi.encodePacked(
            uint32(0),
            bytes32(uint256(uint160(address(0x5011)))),
            bytes32(uint256(uint160(mintRecipient))),
            amount,
            bytes32(uint256(uint160(routeSender)))
        );
        return abi.encodePacked(header, body);
    }

    function _hookAddr() internal view returns (address) {
        return factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash);
    }

    function _createHookFwd() internal returns (TransitForwarder) {
        return TransitForwarder(payable(factory.createForwarderWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash)));
    }

    function _transitHook(bytes memory message, bytes memory data) internal {
        _transitHook(message, data, MAX_FEE, FINALITY);
    }

    function _transitHook(bytes memory message, bytes memory data, uint256 maxFee, uint32 finality) internal {
        vm.prank(operator);
        executor.executeTransitWithHook(message, "att", routeSender, DEST_DOMAIN, INBOUND, data, maxFee, finality);
    }

    function _refundHook(bytes memory message) internal {
        vm.prank(operator);
        executor.executeRefundWithHook(message, "att", routeSender, DEST_DOMAIN, INBOUND, hookHash);
    }

    /// @dev A same-executor impl that only allows OTHER_DEST_DOMAIN — moves the allowance for FUTURE routes.
    function _moveAllowance() internal {
        factory.upgradeForwarderImplementation(
            address(
                new TransitForwarder(
                    address(usdc), address(messenger), operator, address(executor), LOCAL_DOMAIN, OTHER_DEST_DOMAIN
                )
            )
        );
    }

    function _nonceUsed(uint256 n) internal view returns (bool) {
        return transmitter.usedNonce(bytes32(n));
    }

    // ══ Factory (FA-H) ══

    function test_FAH1_HookAddressIsDistinctFromLegacyAndPerHash() public {
        address legacy = factory.getForwarderAddress(routeSender, DEST_DOMAIN, INBOUND);
        address hook = _hookAddr();
        address otherHook = factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, keccak256("other"));

        assertTrue(hook != legacy, "same 3-tuple must not collide with the legacy address");
        assertTrue(hook != otherHook, "a different hookData must give a different address");
    }

    /// @dev Circle reverts depositForBurnWithHook on empty hookData, so such a route could only ever be refunded.
    function test_FAH2b_EmptyHookDataRefusedOnAllThreeSurfaces() public {
        bytes32 empty = keccak256("");
        vm.expectRevert(ITransitForwarder.EmptyHookData.selector);
        factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, empty);
        vm.expectRevert(ITransitForwarder.EmptyHookData.selector);
        factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, empty);
        vm.expectRevert(ITransitForwarder.EmptyHookData.selector);
        factory.createForwarderWithHook(routeSender, DEST_DOMAIN, INBOUND, empty);
    }

    /// @dev A beacon rollback below v3 would drop HookRequired from every live hook forwarder.
    function test_FAH9_BeaconCannotRollBackBelowV3() public {
        ForwarderV2Rollback old = new ForwarderV2Rollback(
            address(usdc), address(messenger), operator, address(executor), LOCAL_DOMAIN, DEST_DOMAIN
        );
        vm.expectRevert(TransitForwarderFactory.ForwarderVersionTooLow.selector);
        factory.upgradeForwarderImplementation(address(old));
    }

    /// @dev A factory installed ahead of its v3 beacon fails closed on new hook routes — no address is handed out
    ///      that createForwarderWithHook could not initialize. Legacy routes are unaffected.
    function test_FAH10_HookRoutesRefusedOverAPreV3Beacon() public {
        ForwarderV2Rollback old = new ForwarderV2Rollback(
            address(usdc), address(messenger), operator, address(executor), LOCAL_DOMAIN, DEST_DOMAIN
        );
        TransitForwarderFactory early = TransitForwarderFactory(
            address(
                new ERC1967Proxy(
                    address(new TransitForwarderFactory()),
                    abi.encodeCall(TransitForwarderFactory.initialize, (address(old)))
                )
            )
        );

        vm.expectRevert(TransitForwarderFactory.ForwarderVersionTooLow.selector);
        early.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(TransitForwarderFactory.ForwarderVersionTooLow.selector);
        early.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(TransitForwarderFactory.ForwarderVersionTooLow.selector);
        early.createForwarderWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash);

        early.createForwarder(routeSender, DEST_DOMAIN, LEGACY_NEXT_HOP);
    }

    function test_FAH2_ZeroHashRefusedOnAllThreeSurfaces() public {
        vm.expectRevert(ITransitForwarder.ZeroHookDataHash.selector);
        factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, bytes32(0));
        vm.expectRevert(ITransitForwarder.ZeroHookDataHash.selector);
        factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, bytes32(0));
        vm.expectRevert(ITransitForwarder.ZeroHookDataHash.selector);
        factory.createForwarderWithHook(routeSender, DEST_DOMAIN, INBOUND, bytes32(0));
    }

    /// @dev Same fail-closed rules as the legacy trio — the views revert rather than predict an unusable address.
    function test_FAH3_LegacyGuardsApplyToHookRoutes() public {
        vm.expectRevert(ITransitForwarderFactory.ZeroAddress.selector);
        factory.getForwarderAddressWithHook(address(0), DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(ITransitForwarderFactory.EmptyMintRecipient.selector);
        factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, bytes32(0), hookHash);
        vm.expectRevert(ITransitForwarderFactory.ZeroAddress.selector);
        factory.isForwarderDeployedWithHook(address(0), DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(ITransitForwarderFactory.EmptyMintRecipient.selector);
        factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, bytes32(0), hookHash);
        vm.expectRevert(ITransitForwarderFactory.ZeroAddress.selector);
        factory.createForwarderWithHook(address(0), DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(ITransitForwarderFactory.EmptyMintRecipient.selector);
        factory.createForwarderWithHook(routeSender, DEST_DOMAIN, bytes32(0), hookHash);
        vm.expectRevert(ITransitForwarder.UnsupportedDestination.selector);
        factory.getForwarderAddressWithHook(routeSender, OTHER_DEST_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(ITransitForwarder.UnsupportedDestination.selector);
        factory.isForwarderDeployedWithHook(routeSender, LOCAL_DOMAIN, INBOUND, hookHash);
        vm.expectRevert(ITransitForwarder.UnsupportedDestination.selector);
        factory.createForwarderWithHook(routeSender, OTHER_DEST_DOMAIN, INBOUND, hookHash);
    }

    function test_FAH4_CreateMatchesPredictionAndEmits() public {
        address predicted = _hookAddr();
        assertFalse(factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash));

        vm.expectEmit(true, true, false, true, address(factory));
        emit TransitForwarderDeployedWithHook(predicted, routeSender, DEST_DOMAIN, INBOUND, hookHash);
        TransitForwarder f = _createHookFwd();

        assertEq(address(f), predicted);
        assertTrue(factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash));
        (address s, uint32 d, bytes32 r) = f.getRoute();
        assertEq(s, routeSender);
        assertEq(d, DEST_DOMAIN);
        assertEq(r, INBOUND);
        assertEq(f.hookDataHash(), hookHash);
    }

    function test_FAH5_DuplicateCreateReverts() public {
        address f = address(_createHookFwd());
        vm.expectRevert(abi.encodeWithSelector(ITransitForwarderFactory.ForwarderAlreadyDeployed.selector, f));
        factory.createForwarderWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash);
    }

    /// @dev Hook-route twin of test_TF5d: moving the allowance must not orphan a live hook route from the factory.
    function test_FAH6_DeployedHookRouteStaysResolvableAfterAllowanceMove() public {
        address f = address(_createHookFwd());
        _moveAllowance();

        assertEq(_hookAddr(), f, "the live route must still resolve");
        assertTrue(factory.isForwarderDeployedWithHook(routeSender, DEST_DOMAIN, INBOUND, hookHash));
        vm.expectRevert(ITransitForwarder.UnsupportedDestination.selector);
        factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, keccak256("new route"));
    }

    function test_FAH7_LegacyAndHookCoexistForTheSameTuple() public {
        address legacy = factory.createForwarder(routeSender, DEST_DOMAIN, INBOUND);
        address hook = address(_createHookFwd());
        assertTrue(legacy != hook);
        assertEq(TransitForwarder(payable(legacy)).hookDataHash(), bytes32(0));
        assertEq(TransitForwarder(payable(hook)).hookDataHash(), hookHash);
    }

    /// @dev GOLDEN VECTOR, a literal on purpose: an encoding drift (e.g. to encodePacked) must fail here, not move
    ///      every hook address a burner has already committed to.
    function test_FAH8_HookSaltGoldenVector() public {
        address s = address(0xBEEF);
        bytes32 r = bytes32(uint256(0x1B0F));
        bytes32 h = bytes32(uint256(0x4A5B));
        bytes32 salt = 0x0f5d9839101bb200d57bc086375cd4726713cbb81fd746282bd8477c27095cdd;

        assertEq(keccak256(abi.encode(s, uint32(3), r, h)), salt, "hook salt preimage drifted");
        assertEq(
            factory.getForwarderAddressWithHook(s, 3, r, h),
            Create2.computeAddress(salt, factory.beaconInitCodeHash(), address(factory)),
            "factory must derive the hook address from exactly this salt"
        );
    }

    // ══ Forwarder (F-H) ══

    function test_FH1_StorageLayoutAppendsSlot2Only() public {
        TransitForwarder f = _createHookFwd();
        uint256 expected0 = uint256(uint160(routeSender)) | (uint256(DEST_DOMAIN) << 160);
        assertEq(uint256(vm.load(address(f), bytes32(uint256(0)))), expected0, "slot 0 packing drifted");
        assertEq(vm.load(address(f), bytes32(uint256(1))), INBOUND, "mintRecipient must stay in slot 1");
        assertEq(vm.load(address(f), bytes32(uint256(2))), hookHash, "hookDataHash must occupy slot 2");
        assertEq(vm.load(address(f), bytes32(uint256(3))), bytes32(0), "__gap must start at slot 3");
        assertEq(vm.load(address(legacyFwd), bytes32(uint256(2))), bytes32(0), "legacy routes read slot 2 as zero");
    }

    /// @dev One `initializer` guard for both: a forwarder is a legacy route or a hook route, never both.
    function test_FH2_InitializersAreMutuallyExclusive() public {
        TransitForwarder f = _createHookFwd();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        f.initialize(routeSender, DEST_DOMAIN, INBOUND);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        f.initializeWithHook(routeSender, DEST_DOMAIN, INBOUND, keccak256("x"));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        legacyFwd.initializeWithHook(routeSender, DEST_DOMAIN, LEGACY_NEXT_HOP, hookHash);

        TransitForwarder bare = TransitForwarder(payable(address(new BeaconProxy(factory.beacon(), ""))));
        vm.expectRevert(ITransitForwarder.ZeroHookDataHash.selector);
        bare.initializeWithHook(routeSender, DEST_DOMAIN, INBOUND, bytes32(0));
        vm.expectRevert(ITransitForwarder.EmptyHookData.selector);
        bare.initializeWithHook(routeSender, DEST_DOMAIN, INBOUND, keccak256(""));
    }

    function test_FH3_HookTransitHappyPath() public {
        address f = _hookAddr();
        bytes32 n = bytes32(uint256(3));

        vm.expectEmit(true, false, false, true, f);
        emit TransitCompletedWithHook(n, AMOUNT, MAX_FEE, FINALITY, hookHash);
        _transitHook(_message(n, f, AMOUNT), hookData);

        assertEq(messenger.hookCount(), 1, "must take the hook variant");
        assertEq(messenger.plainCount(), 0);
        assertEq(messenger.lastAmount(), AMOUNT, "the whole minted amount is burned");
        assertEq(messenger.lastDomain(), DEST_DOMAIN);
        assertEq(messenger.lastMintRecipient(), INBOUND);
        assertEq(messenger.lastDestinationCaller(), INBOUND, "destinationCaller is pinned to mintRecipient");
        assertEq(messenger.lastBurnToken(), address(usdc));
        assertEq(messenger.lastMaxFee(), MAX_FEE);
        assertEq(messenger.lastMinFinality(), FINALITY);
        assertEq(messenger.lastHookData(), hookData, "hookData must pass through byte-identical");
        assertEq(usdc.balanceOf(f), 0);
        assertEq(usdc.allowance(f, address(messenger)), 0, "no residual allowance");
    }

    /// @dev Once the forwarder exists the executor skips the factory, so this is the forwarder's own check.
    function test_FH4_TamperedHookDataRejectedByTheForwarder() public {
        address f = address(_createHookFwd());
        bytes memory tampered = abi.encode(address(0x7E1A7), abi.encode("channel-0", "dydx1attacker", bytes("")));

        vm.expectRevert(ITransitForwarder.HookDataMismatch.selector);
        _transitHook(_message(bytes32(uint256(4)), f, AMOUNT), tampered);
        assertFalse(_nonceUsed(4), "the failed transit must roll the mint back");
    }

    /// @dev The bypass FR-C5 closes: burning a hook route with no hookData through the legacy entry point.
    function test_FH5_LegacyEntryPointRefusesAHookForwarder() public {
        address f = address(_createHookFwd());

        vm.prank(operator);
        vm.expectRevert(ITransitForwarder.HookRequired.selector);
        executor.executeTransit(
            _message(bytes32(uint256(5)), f, AMOUNT),
            "att",
            routeSender,
            DEST_DOMAIN,
            INBOUND,
            MAX_FEE,
            FINALITY,
            DEST_CALLER
        );

        usdc.mint(f, AMOUNT);
        vm.prank(address(executor));
        vm.expectRevert(ITransitForwarder.HookRequired.selector);
        TransitForwarder(payable(f))
            .transferMinted(_message(bytes32(uint256(55)), f, AMOUNT), AMOUNT, MAX_FEE, FINALITY, DEST_CALLER);
    }

    function test_FH6_HookEntryPointRefusesALegacyForwarder() public {
        vm.prank(operator);
        vm.expectRevert(ITransitForwarder.NotHookForwarder.selector);
        executor.executeTransitWithHook(
            _message(bytes32(uint256(6)), address(legacyFwd), AMOUNT),
            "att",
            routeSender,
            DEST_DOMAIN,
            LEGACY_NEXT_HOP,
            hookData,
            MAX_FEE,
            FINALITY
        );
    }

    function test_FH7_RefundAndRecoveryOnAHookForwarderGoToSender() public {
        address f = _hookAddr();
        _refundHook(_message(bytes32(uint256(7)), f, AMOUNT));
        assertEq(usdc.balanceOf(routeSender), AMOUNT, "refund goes to the route sender");
        assertEq(messenger.hookCount() + messenger.plainCount(), 0, "nothing is burned on the refund path");

        usdc.mint(f, 42);
        vm.prank(operator);
        TransitForwarder(payable(f)).recoverERC20(address(usdc));
        assertEq(usdc.balanceOf(routeSender), AMOUNT + 42);
    }

    /// @dev Hook integrity is checked before everything else, mirroring transferMinted's destinationCaller-first.
    function test_FH8_HookChecksComeFirst() public {
        address f = address(_createHookFwd());
        usdc.mint(f, AMOUNT);
        bytes memory m = _message(bytes32(uint256(8)), f, AMOUNT);

        vm.startPrank(address(executor));
        vm.expectRevert(ITransitForwarder.HookDataMismatch.selector);
        TransitForwarder(payable(f)).transferMintedWithHook(m, AMOUNT, MAX_FEE, 1234, "tampered");

        usdc.mint(address(legacyFwd), AMOUNT);
        vm.expectRevert(ITransitForwarder.NotHookForwarder.selector);
        legacyFwd.transferMintedWithHook(
            _message(bytes32(uint256(88)), address(legacyFwd), AMOUNT), AMOUNT, AMOUNT, 1234, hookData
        );
        vm.stopPrank();
    }

    function test_FH9_LegacyRoutesAreUnaffected() public {
        vm.prank(operator);
        executor.executeTransit(
            _message(bytes32(uint256(9)), address(legacyFwd), AMOUNT),
            "att",
            routeSender,
            DEST_DOMAIN,
            LEGACY_NEXT_HOP,
            MAX_FEE,
            FINALITY,
            DEST_CALLER
        );
        // Pinned so a regression shows up in snapshots/. v3 adds one cold SLOAD (HookRequired) over v2: ≈ +2.5k.
        IGasSnapshot(address(VM)).snapshotGasLastCall("legacy_executeTransit");
        assertEq(messenger.plainCount(), 1);
        assertEq(messenger.hookCount(), 0, "a legacy route must never take the hook variant");
        assertEq(messenger.lastDestinationCaller(), DEST_CALLER);
    }

    function test_FH10_HookEntryPointsRejectStrangers() public {
        address f = address(_createHookFwd());
        bytes memory m = _message(bytes32(uint256(10)), f, AMOUNT);

        vm.startPrank(address(0xBAD));
        vm.expectRevert(ITransitForwarder.NotExecutor.selector);
        TransitForwarder(payable(f)).transferMintedWithHook(m, AMOUNT, MAX_FEE, FINALITY, hookData);
        vm.expectRevert(ITransitExecutor.NotOperator.selector);
        executor.executeTransitWithHook(m, "att", routeSender, DEST_DOMAIN, INBOUND, hookData, MAX_FEE, FINALITY);
        vm.expectRevert(ITransitExecutor.NotOperator.selector);
        executor.executeRefundWithHook(m, "att", routeSender, DEST_DOMAIN, INBOUND, hookHash);
        vm.stopPrank();

        // The operator still cannot push funds itself.
        vm.prank(operator);
        vm.expectRevert(ITransitForwarder.NotExecutor.selector);
        TransitForwarder(payable(f)).transferMintedWithHook(m, AMOUNT, MAX_FEE, FINALITY, hookData);
    }

    /// @dev String literals, so an edit to the declarations cannot move the target along with the assertion.
    function test_FH11_NewEventTopic0sArePinned() public {
        assertEq(
            keccak256("TransitCompletedWithHook(bytes32,uint256,uint256,uint32,bytes32)"),
            ITransitForwarder.TransitCompletedWithHook.selector
        );
        assertEq(
            keccak256("TransitForwarderDeployedWithHook(address,address,uint32,bytes32,bytes32)"),
            ITransitForwarderFactory.TransitForwarderDeployedWithHook.selector
        );
        assertTrue(
            ITransitForwarderFactory.TransitForwarderDeployedWithHook.selector
                != ITransitForwarderFactory.TransitForwarderDeployed.selector
        );
    }

    // ══ Executor (X-H) ══

    function test_XH1_ForwarderIsCreatedOnFirstUse() public {
        address f = _hookAddr();
        assertEq(f.code.length, 0);
        _transitHook(_message(bytes32(uint256(11)), f, AMOUNT), hookData);
        // Fee-quote inputs (FR-S10), mock-messenger baseline. Real-messenger figures: TransitForkInvariants.
        IGasSnapshot(address(VM)).snapshotGasLastCall("hook_executeTransitWithHook_firstUse");
        assertGt(f.code.length, 0, "the hook forwarder was created in the same transaction");
        assertEq(TransitForwarder(payable(f)).hookDataHash(), hookHash);

        _transitHook(_message(bytes32(uint256(111)), f, AMOUNT), hookData);
        IGasSnapshot(address(VM)).snapshotGasLastCall("hook_executeTransitWithHook_reuse");
        assertEq(messenger.hookCount(), 2);
    }

    /// @dev Undeployed: a hookData that is not the committed one predicts a different address → RouteMismatch.
    function test_XH2_WrongHookDataCannotCreateTheNamedForwarder() public {
        address f = _hookAddr();
        vm.expectRevert(ITransitExecutor.RouteMismatch.selector);
        _transitHook(_message(bytes32(uint256(12)), f, AMOUNT), "other");
        assertEq(f.code.length, 0);
        assertFalse(_nonceUsed(12));
    }

    function test_XH3_RefundCreatesOnFirstUseFromTheHashAlone() public {
        address f = _hookAddr();
        _refundHook(_message(bytes32(uint256(13)), f, AMOUNT));
        assertGt(f.code.length, 0);
        assertEq(usdc.balanceOf(routeSender), AMOUNT);
    }

    function test_XH4_PreMintGates() public {
        address f = _hookAddr();
        bytes memory m = _message(bytes32(uint256(14)), f, AMOUNT);

        vm.expectRevert(ITransitForwarder.InvalidFinalityThreshold.selector);
        _transitHook(m, hookData, MAX_FEE, 1234);

        executor.setFactory(address(0));
        vm.expectRevert(ITransitExecutor.FactoryNotSet.selector);
        _transitHook(m, hookData);
        assertFalse(_nonceUsed(14));
    }

    /// @dev A burn-leg failure rolls the mint back, so the same message can be retried.
    function test_XH5_InvalidMaxFeeRollsBackAndRetrySucceeds() public {
        address f = _hookAddr();
        bytes memory m = _message(bytes32(uint256(15)), f, AMOUNT);

        vm.expectRevert(ITransitForwarder.InvalidMaxFee.selector);
        _transitHook(m, hookData, AMOUNT, FINALITY);
        assertFalse(_nonceUsed(15));
        assertEq(f.code.length, 0, "the create rolled back with it");

        _transitHook(m, hookData);
        assertEq(messenger.hookCount(), 1);
    }

    /// @dev The largest hookData CCTP v2 accepts (8192 body − 228 fixed). Size is Circle's limit, not ours: it must
    ///      pass through intact.
    function test_XH6_MaxSizeHookDataPassesThroughIntact() public {
        bytes memory big = new bytes(7964);
        for (uint256 i; i < big.length; i++) {
            big[i] = bytes1(uint8(i));
        }
        address f = factory.getForwarderAddressWithHook(routeSender, DEST_DOMAIN, INBOUND, keccak256(big));
        _transitHook(_message(bytes32(uint256(16)), f, AMOUNT), big);
        assertEq(keccak256(messenger.lastHookData()), keccak256(big));
    }

    /// @dev The access gates stop a stranger's callback first, so the re-entrant call is made AS the authorised caller.
    function test_XH7_HookEntryPointsAreNonReentrant() public {
        address f = _hookAddr();
        bytes memory m = _message(bytes32(uint256(17)), f, AMOUNT);

        // executor guard, reached from inside receiveMessage
        transmitter.setReentry(
            address(executor),
            operator,
            abi.encodeCall(
                executor.executeTransitWithHook,
                (m, "att", routeSender, DEST_DOMAIN, INBOUND, hookData, MAX_FEE, FINALITY)
            )
        );
        vm.expectRevert(ITransitExecutor.Reentrancy.selector);
        _transitHook(m, hookData);

        transmitter.setReentry(
            address(executor),
            operator,
            abi.encodeCall(executor.executeRefundWithHook, (m, "att", routeSender, DEST_DOMAIN, INBOUND, hookHash))
        );
        vm.expectRevert(ITransitExecutor.Reentrancy.selector);
        _refundHook(m);
        transmitter.setReentry(address(0), address(0), "");

        // forwarder guard, reached from inside depositForBurnWithHook
        messenger.setReentry(
            f,
            address(executor),
            abi.encodeCall(TransitForwarder.transferMintedWithHook, (m, AMOUNT, MAX_FEE, FINALITY, hookData))
        );
        vm.expectRevert(ITransitForwarder.Reentrancy.selector);
        _transitHook(m, hookData);
    }

    /// @dev _receiveAndMeasure's three refusals hold on the hook path too, and each rolls the mint back.
    function test_XH8_MintMeasurementErrorsOnTheHookPath() public {
        address f = _hookAddr();
        bytes memory m = _message(bytes32(uint256(18)), f, AMOUNT);

        transmitter.setMode(MockTransmitter.Mode.Fail);
        vm.expectRevert(ITransitExecutor.ReceiveFailed.selector);
        _transitHook(m, hookData);

        transmitter.setMode(MockTransmitter.Mode.Zero);
        vm.expectRevert(ITransitExecutor.NothingMinted.selector);
        _transitHook(m, hookData);

        transmitter.setMode(MockTransmitter.Mode.Short);
        vm.expectRevert(ITransitExecutor.AmountMismatch.selector);
        _refundHook(m);

        assertFalse(_nonceUsed(18), "every refusal must roll the mint back");
        assertEq(f.code.length, 0);
    }

    // ══ Integration (I-H) ══

    /// @dev Hook twin of test_T36: a beacon upgrade moves the allowance for FUTURE routes only. The live route keeps
    ///      its destination AND its hookData commitment.
    function test_IH1_BeaconUpgradeCannotRedirectAHookRoute() public {
        TransitForwarder f = _createHookFwd();
        _moveAllowance();

        _transitHook(_message(bytes32(uint256(21)), address(f), AMOUNT), hookData);
        assertEq(messenger.lastDomain(), DEST_DOMAIN, "funds must still go where the address committed");
        assertEq(messenger.lastMintRecipient(), INBOUND);
        assertEq(messenger.lastHookData(), hookData);
        assertEq(f.hookDataHash(), hookHash);
    }
}
