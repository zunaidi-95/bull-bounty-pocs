// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/BullAgreement.sol";

/// @notice PoC for T3-S1: BullAgreement.createAgreement() accepts an Unless
/// condition whose objection deadline (`value`) is already in the past.
/// The objector therefore NEVER has a window to object, and release()
/// succeeds in the same block as creation: the "optimistic" (pay-unless-
/// objected) agreement pays out immediately with no dispute window at all.
/// The contract validates the analogous window for Veto (1h..365d) and
/// requires expiry > now, but places NO bound on Unless.value.
///
/// Source under test: ~/workspace/bull-bounty/src/BullAgreement.sol,
/// extracted from the Basescan-verified source of the live Base v5
/// BullAgreement 0x6d2497adD067d06490b6D9Ed2a1F80710b4Ec404
/// (solc 0.8.34, optimizer off). Local compile of that source reproduces
/// the live runtime bytecode exactly except for the immutable slots
/// (treasury / feeSigner / escrow) and the metadata hash tail
/// (same length 45804 hex chars; see T3-contracts.md §0).
contract UnlessPastPoC is Test {
    BullAgreement agr;
    uint256 feeSignerPk = 0xBEEF;
    address feeSigner;
    address treasury = address(0xB0B);
    address payer = address(0xA11CE);
    address payee = address(0xB33F);
    address objector = address(0x0BEC);

    function setUp() public {
        feeSigner = vm.addr(feeSignerPk);
        agr = new BullAgreement(treasury, feeSigner, address(0xE5C0));
        vm.deal(payer, 100 ether);
    }

    function _quote(
        BullAgreement.Params memory p,
        uint256 feeWei,
        uint64 qExpiry
    ) internal view returns (BullAgreement.Quote memory q) {
        bytes memory b = abi.encode(
            block.chainid, address(agr), payer, p.payee, p.asset, p.amount
        );
        b = bytes.concat(
            b,
            abi.encode(
                p.expiry,
                p.termsHash,
                keccak256(abi.encode(p.conditions)),
                feeWei,
                qExpiry
            )
        );
        bytes32 qh = keccak256(b);
        bytes32 digest = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", qh)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(feeSignerPk, digest);
        q = BullAgreement.Quote({
            feeWei: feeWei,
            expiry: qExpiry,
            sig: abi.encodePacked(r, s, v)
        });
    }

    function _params(
        uint256 unlessValue
    ) internal view returns (BullAgreement.Params memory p) {
        BullAgreement.Condition[] memory cs = new BullAgreement.Condition[](1);
        cs[0] = BullAgreement.Condition({
            kind: BullAgreement.Kind.Unless,
            target: objector,
            data: "",
            value: unlessValue
        });
        p = BullAgreement.Params({
            payee: payee,
            asset: address(0),
            amount: 1 ether,
            expiry: uint64(block.timestamp + 30 days),
            termsHash: bytes32(0),
            conditions: cs
        });
    }

    /// @notice Unless deadline one hour in the past: creation succeeds,
    /// object() reverts (window already over), release() pays out at once.
    function testUnlessValueInPastReleasesImmediately() public {
        vm.warp(1_764_854_300); // ~2026-12-04 14:38 UTC, the live chain's "now"
        uint256 pastValue = block.timestamp - 1 hours;
        BullAgreement.Params memory p = _params(pastValue);
        BullAgreement.Quote memory q = _quote(p, 0, uint64(block.timestamp + 1 hours));

        vm.prank(payer);
        uint256 id = agr.createAgreement{value: 1 ether}(p, q);
        assertEq(id, 1);

        // The objector never had a window: object() reverts.
        vm.prank(objector);
        vm.expectRevert(BullAgreement.BadState.selector);
        agr.object(id, 0);

        // And the payee can release in the very same block.
        uint256 before = payee.balance;
        vm.prank(address(0xCA11));
        agr.release(id);
        assertEq(payee.balance, before + 1 ether);
        assertEq(uint8(agr.agreement(id).status), 2); // Released
    }

    /// @notice Control: Unless deadline 24h in the future behaves as
    /// documented -- release() reverts before the window passes, and a
    /// timely objection blocks release forever.
    function testUnlessValueInFutureNeedsWindow() public {
        uint256 futureValue = block.timestamp + 24 hours;
        BullAgreement.Params memory p = _params(futureValue);
        BullAgreement.Quote memory q = _quote(p, 0, uint64(block.timestamp + 1 hours));

        vm.prank(payer);
        uint256 id = agr.createAgreement{value: 1 ether}(p, q);

        vm.prank(address(0xCA11));
        vm.expectRevert(BullAgreement.NotMet.selector);
        agr.release(id);

        vm.prank(objector);
        agr.object(id, 0);

        vm.warp(futureValue + 1);
        vm.prank(address(0xCA11));
        vm.expectRevert(BullAgreement.NotMet.selector);
        agr.release(id);
    }
}
