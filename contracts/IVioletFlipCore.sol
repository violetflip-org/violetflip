// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

interface IERC20Minimal {
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IVioletFlipCore {
    enum Status {
        NONE,
        OPEN,
        LOCKED,
        RANDOM_PENDING,
        RANDOM_READY,
        PAYOUT_READY,
        FINALIZED,
        CANCELLED
    }

    enum TicketStatus {
        NONE,
        ACTIVE,
        ELIMINATED,
        FINALIST,
        CANCELLED
    }

    enum Kind {
        REFUND,
        PRIZE,
        FEE
    }

    enum CancelReason {
        NONE,
        UNDER_MINIMUM,
        REQUEST_TIMEOUT,
        SEED_TIMEOUT
    }

    enum NextAction {
        NONE,
        OPEN_EPOCH,
        CLOSE_EPOCH,
        REQUEST_RANDOMNESS,
        CANCEL_REQUEST_TIMEOUT,
        WAIT_RANDOMNESS,
        CANCEL_SEED_TIMEOUT,
        SETTLE_ATTEMPTS,
        FINALIZE_EPOCH
    }

    struct FutureConfig {
        address treasuryA;
        address treasuryB;
        uint256 vrfSubscriptionId;
        bytes32 vrfKeyHash;
        uint32 vrfCallbackGasLimit;
        uint16 vrfRequestConfirmations;
        bool vrfNativePayment;
        uint16 maxPendingEpochs;
        uint256 maxActivePrincipal;
    }

    struct PendingConfig {
        FutureConfig cfg;
        bytes32 contentHash;
        uint64 proposedAt;
        uint64 activateAfter;
        bool exists;
    }

    struct Epoch {
        uint256 id;
        uint256 price;
        uint256 dayId;
        Status status;
        bytes32 rulesHash;
        uint256 configVersion;
        bytes32 configHash;
        address treasuryA;
        address treasuryB;
        uint256 vrfSubscriptionId;
        bytes32 vrfKeyHash;
        uint32 vrfCallbackGasLimit;
        uint16 vrfRequestConfirmations;
        bool vrfNativePayment;
        uint64 openedAt;
        uint64 closesAt;
        uint64 salesCutoff;
        uint64 lockedAt;
        uint64 requestDeadline;
        uint64 requestedAt;
        uint64 seedDeadline;
        uint256 requestId;
        bool requestIssued;
        bool seedReady;
        uint256 seed;
        bool oracleStallFlagged;
        uint64 stallFlaggedAt;
        CancelReason cancelReason;
        uint16 totalTickets;
        uint16 liveTickets;
        uint256 nextAttemptId;
        uint256 validRoundCount;
        uint256 invalidAttemptCount;
    }

    struct Ticket {
        uint256 id;
        address owner;
        TicketStatus status;
        uint256 balance;
        uint256 endBalance;
        uint256 refund;
        uint256 prize;
    }

    struct Ledger {
        uint256 totalDeposited;
        uint256 activeBalance;
        uint256 refundsOutstanding;
        uint256 prizesOutstanding;
        uint256 feesOutstanding;
        uint256 protocolDust;
        uint256 totalPaidOut;
    }

    struct Credit {
        uint256 accrued;
        uint256 paid;
        uint256 outstanding;
    }

    struct Attempt {
        uint256 id;
        bool valid;
        uint256 heads;
        uint256 tails;
        uint256 beforeCount;
        uint256 afterCount;
        uint256 dust;
        uint256 refund;
        uint256 pool;
    }

    struct SystemStatus {
        uint256 chainId;
        uint256 ticketPrice;
        uint256 sellingEpochId;
        bool admissionBlocked;
        bool admissionPaused;
        bool hasStall;
        uint256 pauseCycle;
        uint256 pendingCount;
        uint256 activePrincipal;
        uint256 maxActivePrincipal;
        uint256 configVersion;
        bool hasPendingConfig;
    }

    // ---- Custom Errors ----
    error Reentrancy();
    error InvalidChainId();
    error InvalidToken();
    error InvalidTicketPrice();
    error InvalidCoordinator();
    error InvalidGovernance();
    error InvalidGuardian();
    error InvalidRulesHash();
    error InvalidConfig();
    error OnlyGovernance();
    error OnlyGuardianOrGovernance();
    error OnlyCoordinator();
    error InternalPaymentOnly();
    error UnknownEpoch();
    error AdmissionPaused();
    error StaleEpoch();
    error EpochExpired();
    error IntentExpired();
    error RulesMismatch();
    error InvalidAmount();
    error NonIntegralTicketAmount();
    error InsufficientCapacity();
    error BatchLimitExceeded();
    error UnresolvedPrincipalLimit();
    error OutstandingRequestLimit();
    error TokenTransferFailed();
    error InexactTokenTransfer();
    error InvalidState();
    error NotClosable();
    error RequestDeadlinePassed();
    error RequestDeadlineNotReached();
    error SeedDeadlineNotReached();
    error OracleNotStalled();
    error OracleStillStalled();
    error StallAlreadyFlagged();
    error DuplicateRequestId();
    error StaleAttempt();
    error NothingToClaim();
    error InvalidBeneficiary();
    error RefundOwnerOnly();
    error NotUnderfilledRefund();
    error StalePauseCycle();
    error NoPendingConfig();
    error TimelockNotReady();
    error PageLimitExceeded();

    // ---- Events ----
    event EpochOpened(uint256 indexed epochId, uint256 indexed dayId, uint64 closesAt, uint256 configVersion);
    event EpochLocked(uint256 indexed epochId, uint64 salesCutoff, uint64 requestDeadline);
    event EpochCancelled(uint256 indexed epochId, CancelReason reason);
    event TicketsPurchased(
        uint256 indexed epochId,
        address indexed buyer,
        uint256 firstTicketId,
        uint256 count,
        uint256 unitPrice,
        uint256 totalPaid,
        bytes32 rulesHash
    );
    event RandomnessRequested(
        uint256 indexed epochId,
        uint256 indexed requestId,
        uint256 subscriptionId,
        bytes32 keyHash
    );
    event RandomnessStored(uint256 indexed epochId, uint256 indexed requestId, uint256 seed);
    event RandomnessIgnored(uint256 indexed epochId, uint256 indexed requestId, bytes32 reason);
    event AttemptInvalidated(
        uint256 indexed epochId,
        uint256 indexed attemptId,
        uint256 heads,
        uint256 tails,
        uint256 liveCount
    );
    event RoundSettled(
        uint256 indexed epochId,
        uint256 indexed attemptId,
        uint256 indexed validRoundId,
        uint256 beforeCount,
        uint256 afterCount,
        uint256 heads,
        uint256 tails,
        uint256 refundTotal,
        uint256 distributedPool,
        uint256 dustDelta
    );
    event RefundAccrued(uint256 indexed epochId, address indexed beneficiary, uint256 amount);
    event RefundPaid(uint256 indexed epochId, address indexed beneficiary, uint256 amount);
    event FinalistsDetermined(
        uint256 indexed epochId,
        address finalist0,
        address finalist1,
        uint256 feeA,
        uint256 feeB,
        uint256 prizePerFinalist,
        uint256 dustDelta
    );
    event PayoutAccrued(uint256 indexed epochId, address indexed beneficiary, Kind kind, uint256 amount);
    event PayoutPaid(uint256 indexed epochId, address indexed beneficiary, Kind kind, uint256 amount);
    event PayoutFailed(uint256 indexed epochId, address indexed beneficiary, Kind kind, uint256 amount);
    event EpochFinalized(uint256 indexed epochId);
    event OracleStallFlagged(uint256 indexed epochId, uint64 requestedAt, uint64 flaggedAt);
    event AdmissionPauseChanged(uint256 indexed pauseCycle, bool paused, address indexed actor);
    event ConfigScheduled(
        uint256 indexed nextVersion,
        bytes32 indexed contentHash,
        uint64 proposedAt,
        uint64 activateAfter,
        address indexed proposer
    );
    event ConfigScheduleCancelled(bytes32 indexed contentHash, address indexed actor);
    event ConfigActivated(uint256 indexed configVersion, bytes32 indexed contentHash, address indexed actor);

    // ---- External Functions ----
    function ensureOpenEpoch() external returns (uint256 epochId);
    function buyAmount(
        uint256 expectedEpochId,
        uint256 amount,
        uint64 deadline,
        bytes32 expectedRulesHash
    ) external returns (uint256 firstTicketId);
    function closeEpoch(uint256 epochId) external;
    function requestEpochRandomness(uint256 epochId) external returns (uint256 requestId);
    function settleAttempts(uint256 epochId, uint256 expectedNextAttemptId, uint8 maxAttempts) external;
    function finalizeEpoch(uint256 epochId) external;
    function claimRefund(uint256 epochId) external returns (uint256 amount);
    function claimRefundFor(uint256 epochId, address beneficiary) external returns (uint256 amount);
    function payOutstanding(uint256 epochId, address beneficiary, Kind kind) external returns (uint256 amount);
    function cancelBeforeRandomness(uint256 epochId) external;
    function cancelAfterSeedTimeout(uint256 epochId) external;
    function flagOracleStall(uint256 epochId) external;
    function guardianPause() external;
    function resumeAdmission(uint256 expectedPauseCycle) external;
    function scheduleConfig(FutureConfig calldata nextCfg) external;
    function cancelScheduledConfig() external;
    function activateConfig() external;

    // ---- Views ----
    function getEpoch(uint256 epochId) external view returns (Epoch memory);
    function getTicket(uint256 epochId, uint256 index) external view returns (Ticket memory);
    function getTicketsPage(uint256 epochId, uint256 offset, uint256 limit) external view returns (Ticket[] memory);
    function getLedger(uint256 epochId) external view returns (Ledger memory);
    function getCredit(uint256 epochId, address beneficiary, Kind kind) external view returns (Credit memory);
    function getClaimable(
        uint256 epochId,
        address beneficiary
    ) external view returns (Credit memory refund, Credit memory prize, Credit memory fee);
    function getAttempt(uint256 epochId, uint256 attemptId) external view returns (Attempt memory);
    function getNextAction(
        uint256 epochId
    ) external view returns (NextAction action, uint256 expectedNextAttemptId, uint256 executableAt, bytes32 reason);
    function getSystemStatus() external view returns (SystemStatus memory);
    function getPendingEpochs() external view returns (uint256[] memory);
    function verifyLedger(uint256 epochId) external view returns (bool);
    function backingConserved() external view returns (bool);
}
