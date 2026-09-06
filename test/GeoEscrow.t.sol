// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GeoEscrow} from "../src/GeoEscrow.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Test suite GeoEscrow — cover semua transisi status, revert path, event, dan reentrancy.
contract GeoEscrowTest is Test {
    GeoEscrow escrow;

    address owner = address(this);
    address oracle = makeAddr("oracle");
    address arbiter = makeAddr("arbiter");
    address client = makeAddr("client");
    address freelancer = makeAddr("freelancer");
    address stranger = makeAddr("stranger");

    uint256 constant BUDGET = 1 ether;
    bytes32 constant QUERY_HASH = keccak256("query-pool");
    bytes32 constant DELIVERABLE_HASH = keccak256("deliverable");
    bytes32 constant VERDICT_HASH = keccak256("verdict");

    function setUp() public {
        escrow = new GeoEscrow(oracle, arbiter);
        vm.deal(client, 100 ether);
        vm.deal(freelancer, 100 ether);
        vm.deal(stranger, 100 ether);
    }

    // ============ HELPERS ============
    function _createJob() internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = escrow.createJob{value: BUDGET}(QUERY_HASH, uint64(block.timestamp + 1 days));
    }

    function _createAndAccept() internal returns (uint256 jobId) {
        jobId = _createJob();
        uint256 bond = escrow.requiredBond(jobId);
        vm.prank(freelancer);
        escrow.acceptJob{value: bond}(jobId);
    }

    function _createAcceptSubmit() internal returns (uint256 jobId) {
        jobId = _createAndAccept();
        vm.prank(freelancer);
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
    }

    function _createAcceptSubmitVerify() internal returns (uint256 jobId) {
        jobId = _createAcceptSubmit();
        vm.prank(oracle);
        escrow.confirmStructural(jobId);
    }

    function _status(uint256 jobId) internal view returns (GeoEscrow.Status) {
        return GeoEscrow.Status(escrow.getJob(jobId).status);
    }

    // ============ CONSTRUCTOR ============
    function test_constructor_setsOracleArbiterOwner() public view {
        assertEq(escrow.oracle(), oracle);
        assertEq(escrow.arbiter(), arbiter);
        assertEq(escrow.owner(), owner);
    }

    function test_constructor_revertsOnZeroOracle() public {
        vm.expectRevert(bytes("GEO: alamat nol"));
        new GeoEscrow(address(0), arbiter);
    }

    function test_constructor_revertsOnZeroArbiter() public {
        vm.expectRevert(bytes("GEO: alamat nol"));
        new GeoEscrow(oracle, address(0));
    }

    // ============ createJob ============
    function test_createJob_success() public {
        uint64 deadline = uint64(block.timestamp + 1 days);

        vm.expectEmit(true, true, false, true);
        emit GeoEscrow.JobCreated(0, client, BUDGET, QUERY_HASH, deadline);
        vm.prank(client);
        uint256 jobId = escrow.createJob{value: BUDGET}(QUERY_HASH, deadline);

        assertEq(jobId, 0);
        assertEq(escrow.jobCount(), 1);
        assertEq(address(escrow).balance, BUDGET);

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.client, client);
        assertEq(j.freelancer, address(0));
        assertEq(j.queryPoolHash, QUERY_HASH);
        assertEq(j.budget, BUDGET);
        assertEq(j.bond, 0);
        assertEq(j.structuralReleased, 0);
        assertEq(j.verificationSeed, bytes32(0));
        assertEq(j.status, uint8(GeoEscrow.Status.Open));
        assertEq(j.acceptDeadline, deadline);
    }

    function test_createJob_incrementsJobId() public {
        uint256 id0 = _createJob();
        uint256 id1 = _createJob();
        assertEq(id0, 0);
        assertEq(id1, 1);
        assertEq(escrow.jobCount(), 2);
    }

    function test_createJob_revertsOnZeroBudget() public {
        vm.prank(client);
        vm.expectRevert(bytes("GEO: budget nol"));
        escrow.createJob(QUERY_HASH, uint64(block.timestamp + 1 days));
    }

    function test_createJob_revertsOnZeroHash() public {
        vm.prank(client);
        vm.expectRevert(bytes("GEO: hash kosong"));
        escrow.createJob{value: BUDGET}(bytes32(0), uint64(block.timestamp + 1 days));
    }

    function test_createJob_revertsOnPastDeadline() public {
        vm.prank(client);
        vm.expectRevert(bytes("GEO: deadline sudah lewat"));
        escrow.createJob{value: BUDGET}(QUERY_HASH, uint64(block.timestamp));
    }

    // ============ reclaimExpired ============
    function test_reclaimExpired_success() public {
        uint64 deadline = uint64(block.timestamp + 1 days);
        vm.prank(client);
        uint256 jobId = escrow.createJob{value: BUDGET}(QUERY_HASH, deadline);

        vm.warp(deadline + 1);
        uint256 balBefore = client.balance;

        vm.expectEmit(true, true, false, true);
        emit GeoEscrow.Reclaimed(jobId, client, BUDGET);
        vm.prank(client);
        escrow.reclaimExpired(jobId);

        assertEq(client.balance, balBefore + BUDGET);
        assertEq(address(escrow).balance, 0);
        assertEq(uint8(_status(jobId)), uint8(GeoEscrow.Status.Refunded));
    }

    function test_reclaimExpired_revertsIfNotClient() public {
        uint256 jobId = _createJob();
        vm.warp(block.timestamp + 2 days);
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan client"));
        escrow.reclaimExpired(jobId);
    }

    function test_reclaimExpired_revertsIfNotOpen() public {
        uint256 jobId = _createAndAccept();
        vm.warp(block.timestamp + 2 days);
        vm.prank(client);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.reclaimExpired(jobId);
    }

    function test_reclaimExpired_revertsIfNotExpiredYet() public {
        uint256 jobId = _createJob();
        vm.prank(client);
        vm.expectRevert(bytes("GEO: belum kedaluwarsa"));
        escrow.reclaimExpired(jobId);
    }

    // ============ acceptJob ============
    function test_acceptJob_success() public {
        uint256 jobId = _createJob();
        uint256 bond = escrow.requiredBond(jobId);
        assertEq(bond, (BUDGET * 500) / 10_000);

        vm.expectEmit(true, true, false, true);
        emit GeoEscrow.JobAccepted(jobId, freelancer, bond);
        vm.prank(freelancer);
        escrow.acceptJob{value: bond}(jobId);

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.freelancer, freelancer);
        assertEq(j.bond, bond);
        assertEq(j.status, uint8(GeoEscrow.Status.Accepted));
        assertEq(address(escrow).balance, BUDGET + bond);
    }

    function test_acceptJob_allowsZeroBondForTinyBudget() public {
        vm.prank(client);
        uint256 jobId = escrow.createJob{value: 1}(QUERY_HASH, uint64(block.timestamp + 1 days));
        assertEq(escrow.requiredBond(jobId), 0);

        vm.prank(freelancer);
        escrow.acceptJob{value: 0}(jobId);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Accepted));
    }

    function test_acceptJob_revertsIfNotOpen() public {
        uint256 jobId = _createAndAccept();
        uint256 bond = escrow.requiredBond(jobId);
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: job tidak terbuka"));
        escrow.acceptJob{value: bond}(jobId);
    }

    function test_acceptJob_revertsIfExpired() public {
        uint64 deadline = uint64(block.timestamp + 1 days);
        vm.prank(client);
        uint256 jobId = escrow.createJob{value: BUDGET}(QUERY_HASH, deadline);
        vm.warp(deadline + 1);

        uint256 bond = escrow.requiredBond(jobId);
        vm.prank(freelancer);
        vm.expectRevert(bytes("GEO: sudah kedaluwarsa"));
        escrow.acceptJob{value: bond}(jobId);
    }

    function test_acceptJob_revertsIfClientSelfAccepts() public {
        uint256 jobId = _createJob();
        uint256 bond = escrow.requiredBond(jobId);
        vm.prank(client);
        vm.expectRevert(bytes("GEO: client tidak boleh ambil sendiri"));
        escrow.acceptJob{value: bond}(jobId);
    }

    function test_acceptJob_revertsIfBondMismatch() public {
        uint256 jobId = _createJob();
        vm.prank(freelancer);
        vm.expectRevert(bytes("GEO: nilai bond tidak sesuai"));
        escrow.acceptJob{value: 1}(jobId);
    }

    // ============ submitDeliverable ============
    function test_submitDeliverable_success() public {
        uint256 jobId = _createAndAccept();

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.DeliverableSubmitted(jobId, DELIVERABLE_HASH);
        vm.prank(freelancer);
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.deliverableHash, DELIVERABLE_HASH);
        assertEq(j.status, uint8(GeoEscrow.Status.Submitted));
    }

    function test_submitDeliverable_revertsIfNotFreelancer() public {
        uint256 jobId = _createAndAccept();
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan freelancer job ini"));
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
    }

    function test_submitDeliverable_revertsIfWrongStatus() public {
        uint256 jobId = _createAcceptSubmit(); // sudah Submitted
        vm.prank(freelancer);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
    }

    function test_submitDeliverable_revertsOnZeroHash() public {
        uint256 jobId = _createAndAccept();
        vm.prank(freelancer);
        vm.expectRevert(bytes("GEO: hash kosong"));
        escrow.submitDeliverable(jobId, bytes32(0));
    }

    // ============ confirmStructural ============
    function test_confirmStructural_success() public {
        uint256 jobId = _createAcceptSubmit();
        uint256 expectedAmount = (BUDGET * 2000) / 10_000;
        bytes32 seed = bytes32(uint256(12345));
        uint256 balBefore = freelancer.balance;

        vm.prevrandao(seed);
        vm.prank(oracle);
        escrow.confirmStructural(jobId);

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.structuralReleased, expectedAmount);
        assertEq(j.status, uint8(GeoEscrow.Status.Verifying));
        assertEq(j.verificationSeed, seed);
        assertEq(escrow.verificationSeed(jobId), seed);
        assertEq(freelancer.balance, balBefore + expectedAmount);
    }

    function test_confirmStructural_revertsIfNotOracle() public {
        uint256 jobId = _createAcceptSubmit();
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan oracle"));
        escrow.confirmStructural(jobId);
    }

    function test_confirmStructural_revertsIfWrongStatus() public {
        uint256 jobId = _createAndAccept(); // Accepted, belum Submitted
        vm.prank(oracle);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.confirmStructural(jobId);
    }

    // ============ rejectStructural ============
    function test_rejectStructural_success_allowsResubmit() public {
        uint256 jobId = _createAcceptSubmit();

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.StructuralRejected(jobId, "konten tidak relevan");
        vm.prank(oracle);
        escrow.rejectStructural(jobId, "konten tidak relevan");

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.status, uint8(GeoEscrow.Status.Accepted));
        assertEq(j.deliverableHash, bytes32(0));

        // freelancer submit ulang dari status Accepted
        vm.prank(freelancer);
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
        j = escrow.getJob(jobId);
        assertEq(j.status, uint8(GeoEscrow.Status.Submitted));
        assertEq(j.deliverableHash, DELIVERABLE_HASH);
    }

    function test_rejectStructural_revertsIfNotOracle() public {
        uint256 jobId = _createAcceptSubmit();
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan oracle"));
        escrow.rejectStructural(jobId, "x");
    }

    function test_rejectStructural_revertsIfWrongStatus() public {
        uint256 jobId = _createAndAccept(); // Accepted, belum Submitted
        vm.prank(oracle);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.rejectStructural(jobId, "x");
    }

    // ============ settleRelease / settleRefund ============
    function test_settleRelease_success() public {
        uint256 jobId = _createAcceptSubmitVerify();
        GeoEscrow.JobView memory jv = escrow.getJob(jobId);
        uint256 expectedPayout = (BUDGET - jv.structuralReleased) + jv.bond;
        uint256 balBefore = freelancer.balance;

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.Settled(jobId, true, false, freelancer, expectedPayout, VERDICT_HASH);
        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.BondSettled(jobId, freelancer, jv.bond, false);
        vm.prank(oracle);
        escrow.settleRelease(jobId, VERDICT_HASH);

        assertEq(freelancer.balance, balBefore + expectedPayout);
        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.status, uint8(GeoEscrow.Status.ReleasedFull));
        assertEq(j.verdictHash, VERDICT_HASH);
        assertEq(address(escrow).balance, 0);
    }

    function test_settleRefund_success_slashesBond() public {
        uint256 jobId = _createAcceptSubmitVerify();
        GeoEscrow.JobView memory jv = escrow.getJob(jobId);
        uint256 expectedPayout = (BUDGET - jv.structuralReleased) + jv.bond;
        uint256 balBefore = client.balance;

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.Settled(jobId, false, false, client, expectedPayout, VERDICT_HASH);
        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.BondSettled(jobId, client, jv.bond, true);
        vm.prank(oracle);
        escrow.settleRefund(jobId, VERDICT_HASH);

        assertEq(client.balance, balBefore + expectedPayout);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Refunded));
        assertEq(address(escrow).balance, 0);
    }

    function test_settleRelease_revertsIfNotOracle() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan oracle"));
        escrow.settleRelease(jobId, VERDICT_HASH);
    }

    function test_settleRelease_revertsIfWrongStatus() public {
        uint256 jobId = _createAcceptSubmit(); // Submitted, belum Verifying
        vm.prank(oracle);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.settleRelease(jobId, VERDICT_HASH);
    }

    // ============ raiseDispute ============
    function test_raiseDispute_success() public {
        uint256 jobId = _createAcceptSubmitVerify();

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.DisputeRaised(jobId, VERDICT_HASH);
        vm.prank(oracle);
        escrow.raiseDispute(jobId, VERDICT_HASH);

        GeoEscrow.JobView memory j = escrow.getJob(jobId);
        assertEq(j.status, uint8(GeoEscrow.Status.Disputed));
        assertEq(j.verdictHash, VERDICT_HASH);
    }

    function test_raiseDispute_revertsIfNotOracle() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan oracle"));
        escrow.raiseDispute(jobId, VERDICT_HASH);
    }

    function test_raiseDispute_revertsIfWrongStatus() public {
        uint256 jobId = _createAcceptSubmit(); // Submitted, belum Verifying
        vm.prank(oracle);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.raiseDispute(jobId, VERDICT_HASH);
    }

    // ============ arbiterDecide ============
    function test_arbiterDecide_toFreelancer_success() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(oracle);
        escrow.raiseDispute(jobId, VERDICT_HASH);

        GeoEscrow.JobView memory jv = escrow.getJob(jobId);
        uint256 expectedPayout = (BUDGET - jv.structuralReleased) + jv.bond;
        uint256 balBefore = freelancer.balance;

        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.Settled(jobId, true, true, freelancer, expectedPayout, VERDICT_HASH);
        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.BondSettled(jobId, freelancer, jv.bond, false);
        vm.expectEmit(true, false, false, true);
        emit GeoEscrow.ArbiterDecided(jobId, true);
        vm.prank(arbiter);
        escrow.arbiterDecide(jobId, true);

        assertEq(freelancer.balance, balBefore + expectedPayout);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.ReleasedFull));
    }

    function test_arbiterDecide_toClient_success() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(oracle);
        escrow.raiseDispute(jobId, VERDICT_HASH);

        GeoEscrow.JobView memory jv = escrow.getJob(jobId);
        uint256 expectedPayout = (BUDGET - jv.structuralReleased) + jv.bond;
        uint256 balBefore = client.balance;

        vm.prank(arbiter);
        escrow.arbiterDecide(jobId, false);

        assertEq(client.balance, balBefore + expectedPayout);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Refunded));
    }

    function test_arbiterDecide_revertsIfNotArbiter() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(oracle);
        escrow.raiseDispute(jobId, VERDICT_HASH);

        vm.prank(stranger);
        vm.expectRevert(bytes("GEO: bukan arbiter"));
        escrow.arbiterDecide(jobId, true);
    }

    function test_arbiterDecide_revertsIfNotDisputed() public {
        uint256 jobId = _createAcceptSubmitVerify(); // Verifying, belum Disputed
        vm.prank(arbiter);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.arbiterDecide(jobId, true);
    }

    // ============ escalateStuckJob ============
    function test_escalateStuckJob_fromSubmitted() public {
        uint256 jobId = _createAcceptSubmit();
        vm.warp(block.timestamp + 7 days + 1);
        vm.prank(stranger); // siapa saja
        escrow.escalateStuckJob(jobId);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Disputed));
    }

    function test_escalateStuckJob_fromVerifying() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.warp(block.timestamp + 7 days + 1);
        escrow.escalateStuckJob(jobId);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Disputed));
    }

    function test_escalateStuckJob_revertsBeforeTimeout() public {
        uint256 jobId = _createAcceptSubmit();
        vm.expectRevert(bytes("GEO: belum timeout"));
        escrow.escalateStuckJob(jobId);
    }

    function test_escalateStuckJob_revertsIfWrongStatus() public {
        uint256 jobId = _createAndAccept(); // Accepted
        vm.warp(block.timestamp + 7 days + 1);
        vm.expectRevert(bytes("GEO: status salah"));
        escrow.escalateStuckJob(jobId);
    }

    function test_escalateStuckJob_respectsConfigurableTimeout() public {
        escrow.setVerifyTimeout(1 hours);
        uint256 jobId = _createAcceptSubmit();
        vm.warp(block.timestamp + 1 hours + 1);
        escrow.escalateStuckJob(jobId);
        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Disputed));
    }

    // ============ admin ============
    function test_setOracle_success() public {
        address newOracle = makeAddr("newOracle");
        vm.expectEmit(false, false, false, true);
        emit GeoEscrow.OracleChanged(oracle, newOracle);
        escrow.setOracle(newOracle);
        assertEq(escrow.oracle(), newOracle);
    }

    function test_setOracle_revertsIfNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        escrow.setOracle(makeAddr("newOracle"));
    }

    function test_setOracle_revertsOnZeroAddress() public {
        vm.expectRevert(bytes("GEO: alamat nol"));
        escrow.setOracle(address(0));
    }

    function test_setArbiter_success() public {
        address newArbiter = makeAddr("newArbiter");
        vm.expectEmit(false, false, false, true);
        emit GeoEscrow.ArbiterChanged(arbiter, newArbiter);
        escrow.setArbiter(newArbiter);
        assertEq(escrow.arbiter(), newArbiter);
    }

    function test_setArbiter_revertsIfNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        escrow.setArbiter(makeAddr("newArbiter"));
    }

    function test_setArbiter_revertsOnZeroAddress() public {
        vm.expectRevert(bytes("GEO: alamat nol"));
        escrow.setArbiter(address(0));
    }

    function test_setVerifyTimeout_success() public {
        vm.expectEmit(false, false, false, true);
        emit GeoEscrow.VerifyTimeoutChanged(7 days, 1 hours);
        escrow.setVerifyTimeout(1 hours);
        assertEq(escrow.verifyTimeout(), 1 hours);
    }

    function test_setVerifyTimeout_revertsIfNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        escrow.setVerifyTimeout(1 hours);
    }

    function test_setVerifyTimeout_revertsOnZero() public {
        vm.expectRevert(bytes("GEO: timeout nol"));
        escrow.setVerifyTimeout(0);
    }

    // ============ VIEW ============
    function test_requiredBond_calculatesFivePercent() public {
        uint256 jobId = _createJob();
        assertEq(escrow.requiredBond(jobId), (BUDGET * 500) / 10_000);
    }

    function testFuzz_requiredBond_isFivePercentOfBudget(uint96 budget) public {
        vm.assume(budget > 0);
        vm.deal(client, budget);
        vm.prank(client);
        uint256 jobId = escrow.createJob{value: budget}(QUERY_HASH, uint64(block.timestamp + 1 days));
        assertEq(escrow.requiredBond(jobId), (uint256(budget) * 500) / 10_000);
    }

    // ============ REENTRANCY ============
    function test_reentrancy_reclaimExpired_blocked() public {
        ReentrantAttacker attacker = new ReentrantAttacker(escrow);
        vm.deal(address(attacker), 10 ether);

        uint64 deadline = uint64(block.timestamp + 1 days);
        uint256 jobId = attacker.createAndTrigger{value: BUDGET}(QUERY_HASH, deadline);

        vm.warp(deadline + 1);
        vm.expectRevert(bytes("GEO: transfer gagal"));
        attacker.reclaim();

        // job tidak berubah status sama sekali karena seluruh tx di-revert
        assertEq(uint8(_status(jobId)), uint8(GeoEscrow.Status.Open));
    }

    // ============ INTEGRASI END-TO-END ============
    function test_fullHappyPath_end2end() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(oracle);
        escrow.settleRelease(jobId, VERDICT_HASH);

        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.ReleasedFull));
        assertEq(address(escrow).balance, 0);
    }

    function test_fullDisputePath_end2end() public {
        uint256 jobId = _createAcceptSubmitVerify();
        vm.prank(oracle);
        escrow.raiseDispute(jobId, VERDICT_HASH);
        vm.prank(arbiter);
        escrow.arbiterDecide(jobId, false);

        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.Refunded));
        assertEq(address(escrow).balance, 0);
    }

    function test_fullRejectThenResubmitPath_end2end() public {
        uint256 jobId = _createAcceptSubmit();
        vm.prank(oracle);
        escrow.rejectStructural(jobId, "kurang relevan");

        vm.prank(freelancer);
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
        vm.prank(oracle);
        escrow.confirmStructural(jobId);
        vm.prank(oracle);
        escrow.settleRelease(jobId, VERDICT_HASH);

        assertEq(escrow.getJob(jobId).status, uint8(GeoEscrow.Status.ReleasedFull));
        assertEq(address(escrow).balance, 0);
    }

    function testFuzz_fullHappyPath_conservesFunds(uint256 budgetSeed) public {
        uint256 budget = bound(budgetSeed, 1, 50 ether);

        vm.prank(client);
        uint256 jobId = escrow.createJob{value: budget}(QUERY_HASH, uint64(block.timestamp + 1 days));

        uint256 bond = escrow.requiredBond(jobId);
        vm.prank(freelancer);
        escrow.acceptJob{value: bond}(jobId);

        vm.prank(freelancer);
        escrow.submitDeliverable(jobId, DELIVERABLE_HASH);
        vm.prank(oracle);
        escrow.confirmStructural(jobId);

        uint256 structuralAmount = (budget * 2000) / 10_000;
        uint256 balBeforeSettle = freelancer.balance;

        vm.prank(oracle);
        escrow.settleRelease(jobId, VERDICT_HASH);

        assertEq(freelancer.balance, balBeforeSettle + (budget - structuralAmount) + bond);
        assertEq(address(escrow).balance, 0);
    }
}

/// @dev Kontrak penyerang untuk memverifikasi `nonReentrant` memblokir reentrancy di `_payout`.
contract ReentrantAttacker {
    GeoEscrow public immutable escrow;
    uint256 public jobId;
    bool public attack;

    constructor(GeoEscrow _escrow) {
        escrow = _escrow;
    }

    function createAndTrigger(bytes32 queryPoolHash, uint64 deadline) external payable returns (uint256) {
        jobId = escrow.createJob{value: msg.value}(queryPoolHash, deadline);
        return jobId;
    }

    function reclaim() external {
        attack = true;
        escrow.reclaimExpired(jobId);
    }

    receive() external payable {
        if (attack) {
            attack = false;
            escrow.reclaimExpired(jobId); // wajib revert karena nonReentrant
        }
    }
}
