// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Escrow GEO freelance memakai tBNB native — tanpa token ERC20 tambahan.
/// @dev Bentuk & nama event/`getJob()` mengikuti spek yang dikunci di
///      `geo-escrow-ringkasan-3-bagian.md` §3 — jangan diubah tanpa sinkron ulang ke tim backend/indexer.
contract GeoEscrow is ReentrancyGuard, Ownable {

    enum Status {
        Open, Accepted, Submitted, Verifying, Disputed, ReleasedFull, Refunded
    }

    struct Job {
        address client;
        address freelancer;
        bytes32 queryPoolHash;       // keccak256(canonical JSON: queries+targetCount+multiEngine)
        bytes32 deliverableHash;
        bytes32 verdictHash;
        bytes32 verificationSeed;    // block.prevrandao saat confirmStructural — dasar subset VRF
        uint256 budget;              // dalam wei (native tBNB)
        uint256 bondAmount;
        uint256 structuralReleased;
        uint64  acceptDeadline;
        uint64  submittedAt;
        Status  status;
    }

    /// @dev Bentuk kembalian `getJob()` — dikunci sesuai §3.2 spek (field & urutan persis).
    struct JobView {
        address client;
        address freelancer;
        bytes32 queryPoolHash;
        bytes32 deliverableHash;
        bytes32 verdictHash;
        bytes32 verificationSeed;
        uint256 budget;
        uint256 bond;
        uint256 structuralReleased;
        uint8   status;
        uint256 acceptDeadline;
    }

    uint256 public constant BOND_BPS = 500;         // 5%
    uint256 public constant STRUCTURAL_BPS = 2000;   // 20%

    /// @dev Dulu `constant`; sekarang bisa diubah owner supaya bisa dipendekkan saat demo/testnet.
    uint64  public verifyTimeout = 7 days;

    address public oracle;
    address public arbiter;

    mapping(uint256 => Job) public jobs;
    uint256 public jobCount;

    event JobCreated(uint256 indexed jobId, address indexed client, uint256 budget, bytes32 queryPoolHash, uint256 acceptDeadline);
    event JobAccepted(uint256 indexed jobId, address indexed freelancer, uint256 bond);
    event DeliverableSubmitted(uint256 indexed jobId, bytes32 deliverableHash);
    event StructuralConfirmed(uint256 indexed jobId, uint256 amount, bytes32 seed);
    event StructuralRejected(uint256 indexed jobId, string reason);
    event DisputeRaised(uint256 indexed jobId, bytes32 verdictHash);
    event Settled(uint256 indexed jobId, bool toFreelancer, bool byArbiter, address recipient, uint256 amount, bytes32 verdictHash);
    event BondSettled(uint256 indexed jobId, address recipient, uint256 amount, bool slashed);
    event ArbiterDecided(uint256 indexed jobId, bool toFreelancer);
    event Reclaimed(uint256 indexed jobId, address indexed client, uint256 amount);
    event OracleChanged(address oldOracle, address newOracle);
    event ArbiterChanged(address oldArbiter, address newArbiter);
    event VerifyTimeoutChanged(uint64 oldTimeout, uint64 newTimeout);

    modifier onlyOracle()  { require(msg.sender == oracle,  "GEO: bukan oracle");  _; }
    modifier onlyArbiter() { require(msg.sender == arbiter, "GEO: bukan arbiter"); _; }

    constructor(address _oracle, address _arbiter) Ownable(msg.sender) {
        require(_oracle != address(0) && _arbiter != address(0), "GEO: alamat nol");
        oracle = _oracle;
        arbiter = _arbiter;
    }

    // ============ CLIENT ============
    /// @param queryPoolHash keccak256 komitmen query pool + target
    /// @param acceptDeadline batas waktu ada yang mengambil job
    /// nilai budget = msg.value (dikirim langsung bersama transaksi)
    function createJob(bytes32 queryPoolHash, uint64 acceptDeadline)
        external payable nonReentrant returns (uint256 jobId)
    {
        require(msg.value > 0, "GEO: budget nol");
        require(queryPoolHash != bytes32(0), "GEO: hash kosong");
        require(acceptDeadline > block.timestamp, "GEO: deadline sudah lewat");

        jobId = jobCount++;
        Job storage j = jobs[jobId];
        j.client = msg.sender;
        j.budget = msg.value;
        j.queryPoolHash = queryPoolHash;
        j.acceptDeadline = acceptDeadline;
        j.status = Status.Open;

        emit JobCreated(jobId, msg.sender, msg.value, queryPoolHash, acceptDeadline);
    }

    function reclaimExpired(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        require(msg.sender == j.client, "GEO: bukan client");
        require(j.status == Status.Open, "GEO: status salah");
        require(block.timestamp > j.acceptDeadline, "GEO: belum kedaluwarsa");

        uint256 amount = j.budget;
        j.status = Status.Refunded;                 // efek dulu
        _payout(j.client, amount);                   // interaksi kemudian
        emit Reclaimed(jobId, j.client, amount);
    }

    // ============ FREELANCER ============
    /// bond wajib dikirim persis sejumlah requiredBond(jobId) — cek dulu di frontend
    function acceptJob(uint256 jobId) external payable nonReentrant {
        Job storage j = jobs[jobId];
        require(j.status == Status.Open, "GEO: job tidak terbuka");
        require(block.timestamp <= j.acceptDeadline, "GEO: sudah kedaluwarsa");
        require(msg.sender != j.client, "GEO: client tidak boleh ambil sendiri");

        uint256 bond = requiredBond(jobId);        // KONTRAK yang tentukan, bukan input
        require(msg.value == bond, "GEO: nilai bond tidak sesuai");

        j.freelancer = msg.sender;
        j.bondAmount = bond;
        j.status = Status.Accepted;
        emit JobAccepted(jobId, msg.sender, bond);
    }

    function submitDeliverable(uint256 jobId, bytes32 deliverableHash) external {
        Job storage j = jobs[jobId];
        require(msg.sender == j.freelancer, "GEO: bukan freelancer job ini");
        require(j.status == Status.Accepted, "GEO: status salah");
        require(deliverableHash != bytes32(0), "GEO: hash kosong");

        j.deliverableHash = deliverableHash;
        j.submittedAt = uint64(block.timestamp);
        j.status = Status.Submitted;
        emit DeliverableSubmitted(jobId, deliverableHash);
    }

    // ============ ORACLE (backend, private key server) ============
    function confirmStructural(uint256 jobId) external onlyOracle nonReentrant {
        Job storage j = jobs[jobId];
        require(j.status == Status.Submitted, "GEO: status salah");

        uint256 amount = (j.budget * STRUCTURAL_BPS) / 10_000;  // kontrak yang hitung
        bytes32 seed = bytes32(uint256(block.prevrandao));

        j.structuralReleased = amount;
        j.verificationSeed = seed;
        j.status = Status.Verifying;

        _payout(j.freelancer, amount);
        emit StructuralConfirmed(jobId, amount, seed);
    }

    /// @notice Structural check gagal — kembalikan job ke `Accepted` supaya freelancer submit ulang.
    ///         Tanpa ini job mati permanen di `Submitted`.
    function rejectStructural(uint256 jobId, string calldata reason) external onlyOracle {
        Job storage j = jobs[jobId];
        require(j.status == Status.Submitted, "GEO: status salah");

        j.deliverableHash = bytes32(0);
        j.submittedAt = 0;
        j.status = Status.Accepted;
        emit StructuralRejected(jobId, reason);
    }

    function settleRelease(uint256 jobId, bytes32 verdictHash) external onlyOracle nonReentrant {
        _settle(jobId, true, false, verdictHash);
    }
    function settleRefund(uint256 jobId, bytes32 verdictHash) external onlyOracle nonReentrant {
        _settle(jobId, false, false, verdictHash);
    }
    function raiseDispute(uint256 jobId, bytes32 verdictHash) external onlyOracle {
        Job storage j = jobs[jobId];
        require(j.status == Status.Verifying, "GEO: status salah");
        j.verdictHash = verdictHash;
        j.status = Status.Disputed;
        emit DisputeRaised(jobId, verdictHash);
    }

    // ============ ARBITER (tx dompet sendiri, TANPA backend) ============
    function arbiterDecide(uint256 jobId, bool toFreelancer) external onlyArbiter nonReentrant {
        require(jobs[jobId].status == Status.Disputed, "GEO: status salah");
        _settle(jobId, toFreelancer, true, jobs[jobId].verdictHash);
        emit ArbiterDecided(jobId, toFreelancer);
    }

    // ============ PENGAMAN ANTI-DANA-TERSANGKUT ============
    function escalateStuckJob(uint256 jobId) external {
        Job storage j = jobs[jobId];
        require(j.status == Status.Submitted || j.status == Status.Verifying, "GEO: status salah");
        require(block.timestamp > j.submittedAt + verifyTimeout, "GEO: belum timeout");
        j.status = Status.Disputed;
        emit DisputeRaised(jobId, bytes32(0));
    }

    // ============ VIEW ============
    function requiredBond(uint256 jobId) public view returns (uint256) {
        return (jobs[jobId].budget * BOND_BPS) / 10_000;
    }

    /// @notice Seed VRF yang disimpan saat `confirmStructural` — dasar audit ulang pilihan subset.
    function verificationSeed(uint256 jobId) external view returns (bytes32) {
        return jobs[jobId].verificationSeed;
    }

    /// @notice Ambil seluruh state 1 job — bentuk kembalian dikunci sesuai §3.2, bukan untuk listing massal.
    function getJob(uint256 jobId) external view returns (JobView memory) {
        Job storage j = jobs[jobId];
        return JobView({
            client: j.client,
            freelancer: j.freelancer,
            queryPoolHash: j.queryPoolHash,
            deliverableHash: j.deliverableHash,
            verdictHash: j.verdictHash,
            verificationSeed: j.verificationSeed,
            budget: j.budget,
            bond: j.bondAmount,
            structuralReleased: j.structuralReleased,
            status: uint8(j.status),
            acceptDeadline: j.acceptDeadline
        });
    }

    // ============ INTERNAL ============
    function _settle(uint256 jobId, bool toFreelancer, bool byArbiter, bytes32 verdictHash) internal {
        Job storage j = jobs[jobId];
        require(j.status == Status.Verifying || j.status == Status.Disputed, "GEO: status salah");

        uint256 remainder = j.budget - j.structuralReleased;  // selisih, bukan hitung ulang %
        uint256 bond = j.bondAmount;
        address recipient = toFreelancer ? j.freelancer : j.client;
        bool slashed = !toFreelancer;                          // refund ke client = bond freelancer disita

        j.verdictHash = verdictHash;
        j.status = toFreelancer ? Status.ReleasedFull : Status.Refunded;   // efek dulu…

        _payout(recipient, remainder + bond);                              // …interaksi kemudian (satu transfer)
        emit Settled(jobId, toFreelancer, byArbiter, recipient, remainder + bond, verdictHash);
        emit BondSettled(jobId, recipient, bond, slashed);
    }

    /// transfer native tBNB dengan call{} — BUKAN .transfer()/.send(),
    /// supaya kompatibel dengan wallet kontrak pintar (multisig, dst)
    function _payout(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok, ) = payable(to).call{value: amount}("");
        require(ok, "GEO: transfer gagal");
    }

    // ============ ADMIN ============
    function setOracle(address a) external onlyOwner {
        require(a != address(0), "GEO: alamat nol");
        emit OracleChanged(oracle, a); oracle = a;
    }
    function setArbiter(address a) external onlyOwner {
        require(a != address(0), "GEO: alamat nol");
        emit ArbiterChanged(arbiter, a); arbiter = a;
    }
    function setVerifyTimeout(uint64 newTimeout) external onlyOwner {
        require(newTimeout > 0, "GEO: timeout nol");
        emit VerifyTimeoutChanged(verifyTimeout, newTimeout);
        verifyTimeout = newTimeout;
    }
}
