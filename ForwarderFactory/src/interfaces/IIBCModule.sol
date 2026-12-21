// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Injective ICS-20 transfer precompile at 0x…69, vendored from Injective's precompile spec. Debits the caller's
///      balance directly (no approval); the packet sender — and the refund target on ack error/timeout — is msg.sender.
interface IIBCModule {
    struct TimeoutHeight {
        uint64 revisionNumber;
        uint64 revisionHeight;
    }

    function transfer(
        string calldata sourceChannel, // port is always "transfer"
        string calldata receiver,
        address token, // address(0) for INJ
        uint256 amount,
        TimeoutHeight calldata timeoutHeight, // {0, 0} disables the height timeout
        uint64 timeoutTimestamp, // unix nanoseconds, 0 disables it
        string calldata memo
    ) external returns (uint64 sequence);
}
