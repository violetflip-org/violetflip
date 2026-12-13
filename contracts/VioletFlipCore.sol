// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {VRFV2PlusClient} from "./vendor/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {IVRFCoordinatorV2Plus} from "./vendor/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {IERC20Minimal, IVioletFlipCore} from "./IVioletFlipCore.sol";

/// @title VioletFlipCore
/// @notice Immutable single-pool multi-round coin-flip protocol using native USDC and Chainlink VRF v2.5.
/// @dev Non-upgradeable core. Permissionless advancement supports Scheme A external keepers and future Scheme B wrappers.
///      Governance (Safe multisig) may only pause/resume admissions and schedule 48h-timelocked operational configs for future epochs.
contract VioletFlipCore is IVioletFlipCore {
    // ---- Protocol Constants ----
    uint256 public constant POOL_ID = 0;
    uint8 public constant REQUIRED_TOKEN_DECIMALS = 6;
    uint256 public constant MAX_TICKET_PRICE = 10_000 * 1_000_000;
    uint256 public constant MIN_TICKETS = 3;
    uint256 public constant MAX_TICKETS = 99;
    uint256 public constant FINALIST_COUNT = 2;
    uint256 public constant PER_TX_SEAT_LIMIT = 20;
    uint8 public constant MAX_ATTEMPTS_PER_CALL = 8;
    uint256 public constant MAX_VIEW_PAGE_SIZE = 100;
    uint256 public constant MAX_PENDING_CAP = 32;
    uint256 public constant PLATFORM_FEE_BPS = 600;
    uint256 public constant BPS = 10_000;

    uint256 public constant DAY = 86_400; // Fixed UTC day boundary (offset = 0)
    uint256 public constant REQUEST_WINDOW = 24 hours; // T + 24h
    uint256 public constant ORACLE_STALL_WINDOW = 24 hours; // R + 24h auto-pause admissions
    uint256 public constant SEED_TIMEOUT_WINDOW = 72 hours; // R + 72h full refund & reject late seed
    uint256 public constant CONFIG_TIMELOCK_DELAY = 48 hours; // D08 minimum timelock
    uint256 private constant FINAL_PAYOUT_GAS_LIMIT = 300_000;
    uint32 private constant MIN_CALLBACK_GAS_LIMIT = 100_000;
    uint32 private constant MAX_CALLBACK_GAS_LIMIT = 2_500_000;
    uint16 private constant MAX_REQUEST_CONFIRMATIONS = 200;

    bytes32 public constant DOMAIN = keccak256("VIOLETFLIP_SIDE_V2");

    // ---- Immutables ----
    uint256 public immutable DEPLOY_CHAIN_ID;
    IERC20Minimal public immutable token;
    address public immutable COORDINATOR;
    uint256 public immutable ticketPrice;
    bytes32 public immutable RULES_HASH;
    address public immutable governance; // Safe multisig
    address public immutable guardian; // Emergency pause-only role

    // ---- Reentrancy Guard ----
    uint256 private _locked = 1;

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyGovernance() {
        if (msg.sender != governance) revert OnlyGovernance();
        _;
    }

    // ---- Governance & Operational Config ----
    bool public admissionPaused;
    uint256 public pauseCycle;

    uint256 public configVersion = 1;
    bytes32 public activeConfigHash;
    FutureConfig private activeConfig;
    PendingConfig private pendingConfig;

    // ---- Global Accounting ----
    uint256 public activePrincipal;
    uint256 public outstandingLiabilities;
    uint256 public accountedBacking;
    uint256 public retainedDust;

    // ---- Bounded Pending VRF Index ----
    uint256[] private pending;
    mapping(uint256 => uint256) private pendingIndex; // 1-based index
    mapping(uint256 => uint256) public epochForRequest;

    // ---- Epoch & Seat Storage ----
    struct PackedCredit {
        uint128 accrued;
        uint128 paid;
    }

    struct Seat {
        address owner;
        uint96 id;
    }

    struct Live {
        uint128 mask;
        uint128 balance;
    }

    struct Checkpoint {
        uint128 survivors;
        uint128 beforeBalance;
        uint8 heads;
        uint8 tails;
        uint256 attemptId;
    }

    uint256 public nextEpochId = 1;
    uint256 public nextTicketId = 1;
    uint256 public sellingEpochId;

    mapping(uint256 => Epoch) private epochs;
    mapping(uint256 => Seat[]) private seats;
    mapping(uint256 => Live) private lives;
    mapping(uint256 => uint128) private finalPrizes;
    mapping(uint256 => Ledger) private ledgers;
    mapping(uint256 => mapping(address => mapping(Kind => PackedCredit))) private credits;
    mapping(uint256 => Checkpoint[]) private validRows;

    constructor(
        uint256 expectedChainId_,
        address token_,
        address coordinator_,
        uint256 ticketPrice_,
        bytes32 rulesHash_,
        address governance_,
        address guardian_,
        FutureConfig memory initialConfig_
    ) {
        if (expectedChainId_ == 0 || block.chainid != expectedChainId_) revert InvalidChainId();
        if (token_ == address(0) || token_.code.length == 0) revert InvalidToken();
        if (IERC20Minimal(token_).decimals() != REQUIRED_TOKEN_DECIMALS) revert InvalidToken();
        if (coordinator_ == address(0) || coordinator_.code.length == 0) revert InvalidCoordinator();
        if (ticketPrice_ == 0 || ticketPrice_ > MAX_TICKET_PRICE) revert InvalidTicketPrice();
        if (rulesHash_ == bytes32(0)) revert InvalidRulesHash();
        if (governance_ == address(0) || governance_ == address(this)) revert InvalidGovernance();
        if (guardian_ == address(0) || guardian_ == address(this)) revert InvalidGuardian();

        _validateConfig(initialConfig_, ticketPrice_);

        DEPLOY_CHAIN_ID = expectedChainId_;
        token = IERC20Minimal(token_);
        COORDINATOR = coordinator_;
        ticketPrice = ticketPrice_;
        RULES_HASH = rulesHash_;
        governance = governance_;
        guardian = guardian_;

        activeConfig = initialConfig_;
        activeConfigHash = keccak256(abi.encode(initialConfig_));

        emit ConfigActivated(1, activeConfigHash, msg.sender);
    }

    // ---- Governance & Emergency Pause ----

    function guardianPause() external {
        if (msg.sender != guardian && msg.sender != governance) revert OnlyGuardianOrGovernance();
        if (!admissionPaused) _beginPauseCycle(msg.sender);
    }

    function resumeAdmission(uint256 expectedPauseCycle) external onlyGovernance {
        if (!admissionPaused || expectedPauseCycle != pauseCycle) revert StalePauseCycle();
        if (hasStall()) revert OracleStillStalled();
        admissionPaused = false;
        emit AdmissionPauseChanged(pauseCycle, false, msg.sender);
    }

    function scheduleConfig(FutureConfig calldata nextCfg) external onlyGovernance {
        _validateConfig(nextCfg, ticketPrice);
        bytes32 contentHash = keccak256(abi.encode(nextCfg));
        uint64 proposedAt = uint64(block.timestamp);
        uint64 activateAfter = uint64(block.timestamp + CONFIG_TIMELOCK_DELAY);
        pendingConfig = PendingConfig({
            cfg: nextCfg,
            contentHash: contentHash,
            proposedAt: proposedAt,
            activateAfter: activateAfter,
            exists: true
        });
        emit ConfigScheduled(configVersion + 1, contentHash, proposedAt, activateAfter, msg.sender);
    }

    function cancelScheduledConfig() external onlyGovernance {
        if (!pendingConfig.exists) revert NoPendingConfig();
        bytes32 contentHash = pendingConfig.contentHash;
        delete pendingConfig;
        emit ConfigScheduleCancelled(contentHash, msg.sender);
    }

    function activateConfig() external onlyGovernance {
        if (!pendingConfig.exists) revert NoPendingConfig();
        if (block.timestamp < pendingConfig.activateAfter) revert TimelockNotReady();
        activeConfig = pendingConfig.cfg;
        activeConfigHash = pendingConfig.contentHash;
        uint256 newVersion = ++configVersion;
        delete pendingConfig;
        emit ConfigActivated(newVersion, activeConfigHash, msg.sender);
    }

    function getActiveConfig() external view returns (FutureConfig memory) {
        return activeConfig;
    }

    function getPendingConfig() external view returns (PendingConfig memory) {
        return pendingConfig;
    }

    // ---- Core Lifecycle ----

    function ensureOpenEpoch() external nonReentrant returns (uint256 id) {
        id = sellingEpochId;
        if (id != 0 && block.timestamp >= epochs[id].closesAt) {
            _close(epochs[id]);
            return sellingEpochId; // 0 if admission is paused/stalled
        }
        if (admissionBlocked()) revert AdmissionPaused();
        return id != 0 ? id : _open();
    }

    function buyAmount(
        uint256 expectedEpochId,
        uint256 amount,
        uint64 deadline,
        bytes32 expectedRulesHash
    ) external nonReentrant returns (uint256 firstTicketId) {
        if (admissionBlocked()) revert AdmissionPaused();
        if (sellingEpochId == 0 || sellingEpochId != expectedEpochId) revert StaleEpoch();

        Epoch storage e = _epoch(expectedEpochId);
        if (block.timestamp >= e.closesAt) revert EpochExpired();
        if (block.timestamp > deadline) revert IntentExpired();
        if (expectedRulesHash != e.rulesHash) revert RulesMismatch();
        if (amount == 0) revert InvalidAmount();
        if (amount % ticketPrice != 0) revert NonIntegralTicketAmount();

        uint256 count = amount / ticketPrice;
        if (count > MAX_TICKETS - e.totalTickets) revert InsufficientCapacity();
        if (count > PER_TX_SEAT_LIMIT) revert BatchLimitExceeded();
        if (activePrincipal + amount > activeConfig.maxActivePrincipal) revert UnresolvedPrincipalLimit();

        // Pull exact ERC-20 amount and verify actual backing delta
        uint256 fromBefore = token.balanceOf(msg.sender);
        uint256 backingBefore = actualTokenBacking();
        if (!_safeTransferFrom(msg.sender, address(this), amount)) revert TokenTransferFailed();
        if (
            token.balanceOf(msg.sender) + amount != fromBefore ||
            actualTokenBacking() != backingBefore + amount
        ) revert InexactTokenTransfer();

        activePrincipal += amount;
        accountedBacking += amount;

        firstTicketId = nextTicketId;
        Seat[] storage epochSeats = seats[e.id];
        for (uint256 i; i < count; ++i) {
            uint256 ticketId = nextTicketId++;
            assert(ticketId <= type(uint96).max);
            epochSeats.push(Seat(msg.sender, uint96(ticketId)));
        }

        uint256 newTotal = uint256(e.totalTickets) + count;
        e.totalTickets = uint16(newTotal);
        e.liveTickets = uint16(newTotal);
        lives[e.id] = Live(uint128((uint256(1) << newTotal) - 1), uint128(e.price));

        Ledger storage l = ledgers[e.id];
        l.totalDeposited += amount;
        l.activeBalance += amount;

        emit TicketsPurchased(e.id, msg.sender, firstTicketId, count, ticketPrice, amount, e.rulesHash);

        if (newTotal == MAX_TICKETS) {
            _close(e);
        }
    }

    function closeEpoch(uint256 epochId) external nonReentrant {
        Epoch storage e = _epoch(epochId);
        _close(e);
    }

    function requestEpochRandomness(uint256 epochId) external nonReentrant returns (uint256 requestId) {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.LOCKED) revert InvalidState();
        if (block.timestamp >= e.requestDeadline) revert RequestDeadlinePassed();
        if (pending.length >= activeConfig.maxPendingEpochs) revert OutstandingRequestLimit();

        pending.push(epochId);
        pendingIndex[epochId] = pending.length;

        e.status = Status.RANDOM_PENDING;
        e.requestedAt = uint64(block.timestamp);
        e.seedDeadline = uint64(block.timestamp + SEED_TIMEOUT_WINDOW);
        e.requestIssued = true;

        requestId = IVRFCoordinatorV2Plus(COORDINATOR).requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash: e.vrfKeyHash,
                subId: e.vrfSubscriptionId,
                requestConfirmations: e.vrfRequestConfirmations,
                callbackGasLimit: e.vrfCallbackGasLimit,
                numWords: 1,
                extraArgs: VRFV2PlusClient._argsToBytes(
                    VRFV2PlusClient.ExtraArgsV1({nativePayment: e.vrfNativePayment})
                )
            })
        );

        if (epochForRequest[requestId] != 0) revert DuplicateRequestId();
        epochForRequest[requestId] = epochId;
        e.requestId = requestId;

        emit RandomnessRequested(epochId, requestId, e.vrfSubscriptionId, e.vrfKeyHash);
    }

    /// @notice Fixed-coordinator VRF v2.5 callback. Strictly O(1) storage writes; never reverts on stale/late/duplicate requests.
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata words) external {
        if (msg.sender != COORDINATOR) revert OnlyCoordinator();
        uint256 id = epochForRequest[requestId];
        if (id == 0) {
            emit RandomnessIgnored(0, requestId, "UNKNOWN_REQUEST");
            return;
        }
        Epoch storage e = epochs[id];
        if (words.length != 1) {
            emit RandomnessIgnored(id, requestId, "INVALID_WORD_COUNT");
            return;
        }
        if (e.status != Status.RANDOM_PENDING || e.seedReady) {
            emit RandomnessIgnored(id, requestId, "NOT_PENDING");
            return;
        }
        if (block.timestamp >= e.seedDeadline) {
            emit RandomnessIgnored(id, requestId, "SEED_TIMEOUT_PASSED");
            return;
        }

        e.seed = words[0]; // seed == 0 is valid
        e.seedReady = true;
        e.status = Status.RANDOM_READY;
        _removePending(e);

        emit RandomnessStored(id, requestId, words[0]);
    }

    function flagOracleStall(uint256 epochId) external {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.RANDOM_PENDING) revert InvalidState();
        if (block.timestamp < uint256(e.requestedAt) + ORACLE_STALL_WINDOW) revert OracleNotStalled();
        if (e.oracleStallFlagged) revert StallAlreadyFlagged();
        e.oracleStallFlagged = true;
        e.stallFlaggedAt = uint64(block.timestamp);
        emit OracleStallFlagged(epochId, e.requestedAt, e.stallFlaggedAt);
    }

    function cancelBeforeRandomness(uint256 epochId) external nonReentrant {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.LOCKED) revert InvalidState();
        if (block.timestamp < e.requestDeadline) revert RequestDeadlineNotReached();
        _cancel(e, CancelReason.REQUEST_TIMEOUT);
    }

    function cancelAfterSeedTimeout(uint256 epochId) external nonReentrant {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.RANDOM_PENDING) revert InvalidState();
        if (block.timestamp < e.seedDeadline) revert SeedDeadlineNotReached();
        _removePending(e);
        _cancel(e, CancelReason.SEED_TIMEOUT);
    }

    function settleAttempts(
        uint256 epochId,
        uint256 expectedNextAttemptId,
        uint8 maxAttempts
    ) external nonReentrant {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.RANDOM_READY) revert InvalidState();
        if (expectedNextAttemptId != e.nextAttemptId) revert StaleAttempt();
        if (maxAttempts == 0 || maxAttempts > MAX_ATTEMPTS_PER_CALL) revert BatchLimitExceeded();

        Live memory live = lives[epochId];
        uint256 n = e.liveTickets;
        for (uint256 i; i < maxAttempts && n > FINALIST_COUNT; ++i) {
            n = _attempt(e, live, n);
        }

        lives[epochId] = live;
        e.liveTickets = uint16(n);
        if (n == FINALIST_COUNT) {
            e.status = Status.PAYOUT_READY;
        }
    }

    function finalizeEpoch(uint256 epochId) external nonReentrant {
        Epoch storage e = _epoch(epochId);
        if (e.status != Status.PAYOUT_READY) revert InvalidState();

        Ledger storage l = ledgers[epochId];
        uint256 total = l.activeBalance;
        uint256 feeTotal = (total * PLATFORM_FEE_BPS) / BPS;
        uint256 feeA = feeTotal / 2;
        uint256 feeB = feeTotal - feeA;

        _credit(epochId, e.treasuryA, Kind.FEE, feeA);
        _credit(epochId, e.treasuryB, Kind.FEE, feeB);

        uint256 prizePool = total - feeTotal;
        uint256 prizePerFinalist = prizePool / FINALIST_COUNT;
        uint256 dustDelta = prizePool % FINALIST_COUNT;

        finalPrizes[epochId] = uint128(prizePerFinalist);

        address[2] memory finalists;
        uint256 count;
        uint256 mask = lives[epochId].mask;
        Seat[] storage epochSeats = seats[epochId];
        for (uint256 i; mask >> i != 0; ++i) {
            if (mask & (uint256(1) << i) == 0) continue;
            address owner = epochSeats[i].owner;
            _credit(epochId, owner, Kind.PRIZE, prizePerFinalist);
            finalists[count++] = owner;
        }
        assert(count == FINALIST_COUNT);

        activePrincipal -= total;
        retainedDust += dustDelta;
        l.activeBalance = 0;
        l.protocolDust += dustDelta;
        e.status = Status.FINALIZED;

        emit FinalistsDetermined(
            epochId,
            finalists[0],
            finalists[1],
            feeA,
            feeB,
            prizePerFinalist,
            dustDelta
        );

        // Independent best-effort payouts: one recipient failure never blocks others.
        _tryPayment(epochId, e.treasuryA, Kind.FEE);
        _tryPayment(epochId, e.treasuryB, Kind.FEE);
        _tryPayment(epochId, finalists[0], Kind.PRIZE);
        if (finalists[1] != finalists[0]) {
            _tryPayment(epochId, finalists[1], Kind.PRIZE);
        }

        emit EpochFinalized(epochId);
    }

    function attemptFinalPayment(uint256 epochId, address beneficiary, Kind kind) external {
        if (msg.sender != address(this) || _locked != 2 || kind == Kind.REFUND) revert InternalPaymentOnly();
        _pay(epochId, beneficiary, kind);
    }

    function claimRefund(uint256 epochId) external nonReentrant returns (uint256) {
        _epoch(epochId);
        return _pay(epochId, msg.sender, Kind.REFUND);
    }

    /// @notice Helper allowed strictly for UNDER_MINIMUM (<3 tickets) cancellation. Zero fee/reward; funds go strictly to beneficiary.
    function claimRefundFor(uint256 epochId, address beneficiary) external nonReentrant returns (uint256) {
        if (beneficiary == address(0)) revert InvalidBeneficiary();
        Epoch storage e = _epoch(epochId);
        if (e.cancelReason != CancelReason.UNDER_MINIMUM) revert NotUnderfilledRefund();
        return _pay(epochId, beneficiary, Kind.REFUND);
    }

    function payOutstanding(
        uint256 epochId,
        address beneficiary,
        Kind kind
    ) external nonReentrant returns (uint256) {
        if (beneficiary == address(0)) revert InvalidBeneficiary();
        _epoch(epochId);
        if (kind == Kind.REFUND && msg.sender != beneficiary) revert RefundOwnerOnly();
        return _pay(epochId, beneficiary, kind);
    }

    // ---- Read / View Functions ----

    function actualTokenBacking() public view returns (uint256) {
        return token.balanceOf(address(this));
    }

    function unsolicitedSurplus() external view returns (uint256) {
        uint256 actual = actualTokenBacking();
        return actual > accountedBacking ? actual - accountedBacking : 0;
    }

    function pendingCount() external view returns (uint256) {
        return pending.length;
    }

    function getPendingEpochs() external view returns (uint256[] memory) {
        return pending;
    }

    function hasStall() public view returns (bool) {
        uint256 len = pending.length;
        for (uint256 i; i < len; ++i) {
            if (block.timestamp >= uint256(epochs[pending[i]].requestedAt) + ORACLE_STALL_WINDOW) {
                return true;
            }
        }
        return false;
    }

    function admissionBlocked() public view returns (bool) {
        return admissionPaused || hasStall();
    }

    function backingConserved() external view returns (bool) {
        return
            accountedBacking == activePrincipal + outstandingLiabilities + retainedDust &&
            actualTokenBacking() >= accountedBacking;
    }

    function deriveSide(
        uint256 seed,
        uint256 epochId,
        uint256 attemptId,
        uint256 ticketId
    ) public view returns (uint8) {
        return
            uint8(
                uint256(
                    keccak256(
                        abi.encode(
                            DOMAIN,
                            DEPLOY_CHAIN_ID,
                            address(this),
                            RULES_HASH,
                            seed,
                            epochId,
                            attemptId,
                            ticketId
                        )
                    )
                ) & 1
            );
    }

    function getEpoch(uint256 epochId) external view returns (Epoch memory) {
        return _epoch(epochId);
    }

    function getLedger(uint256 epochId) external view returns (Ledger memory) {
        _epoch(epochId);
        return ledgers[epochId];
    }

    function getCredit(uint256 epochId, address beneficiary, Kind kind) external view returns (Credit memory) {
        _epoch(epochId);
        PackedCredit memory c = credits[epochId][beneficiary][kind];
        return Credit(c.accrued, c.paid, c.accrued - c.paid);
    }

    function getClaimable(
        uint256 epochId,
        address beneficiary
    ) external view returns (Credit memory refund, Credit memory prize, Credit memory fee) {
        _epoch(epochId);
        PackedCredit memory cr = credits[epochId][beneficiary][Kind.REFUND];
        PackedCredit memory cp = credits[epochId][beneficiary][Kind.PRIZE];
        PackedCredit memory cf = credits[epochId][beneficiary][Kind.FEE];
        refund = Credit(cr.accrued, cr.paid, cr.accrued - cr.paid);
        prize = Credit(cp.accrued, cp.paid, cp.accrued - cp.paid);
        fee = Credit(cf.accrued, cf.paid, cf.accrued - cf.paid);
    }

    function getTicket(uint256 epochId, uint256 index) public view returns (Ticket memory t) {
        Epoch storage e = _epoch(epochId);
        Seat storage seat = seats[epochId][index];
        uint256 bit = uint256(1) << index;
        Live storage live = lives[epochId];
        t.id = seat.id;
        t.owner = seat.owner;

        if (e.status == Status.CANCELLED) {
            t.status = TicketStatus.CANCELLED;
            t.endBalance = e.price;
            t.refund = e.price;
        } else if (live.mask & bit != 0) {
            if (e.status == Status.FINALIZED) {
                t.status = TicketStatus.FINALIST;
                t.endBalance = live.balance;
                t.prize = finalPrizes[epochId];
            } else {
                t.status = TicketStatus.ACTIVE;
                t.balance = live.balance;
            }
        } else {
            Checkpoint[] storage rows = validRows[epochId];
            uint256 lo;
            uint256 hi = rows.length;
            while (lo < hi) {
                uint256 mid = (lo + hi) / 2;
                if (rows[mid].survivors & bit == 0) hi = mid;
                else lo = mid + 1;
            }
            t.status = TicketStatus.ELIMINATED;
            t.endBalance = rows[lo].beforeBalance;
            t.refund = t.endBalance / 2;
        }
    }

    function getTicketsPage(
        uint256 epochId,
        uint256 offset,
        uint256 limit
    ) external view returns (Ticket[] memory page) {
        Epoch storage e = _epoch(epochId);
        if (limit > MAX_VIEW_PAGE_SIZE) revert PageLimitExceeded();
        uint256 total = e.totalTickets;
        if (offset >= total || limit == 0) return new Ticket[](0);
        uint256 count = total - offset;
        if (count > limit) count = limit;
        page = new Ticket[](count);
        for (uint256 i; i < count; ++i) {
            page[i] = getTicket(epochId, offset + i);
        }
    }

    function getAttempt(uint256 epochId, uint256 attemptId) external view returns (Attempt memory a) {
        Epoch storage e = _epoch(epochId);
        if (attemptId == 0 || attemptId >= e.nextAttemptId) return a;
        Checkpoint[] storage rows = validRows[epochId];
        uint256 lo;
        uint256 hi = rows.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (rows[mid].attemptId < attemptId) lo = mid + 1;
            else hi = mid;
        }
        a.id = attemptId;
        if (lo < rows.length && rows[lo].attemptId == attemptId) {
            Checkpoint memory row = rows[lo];
            a.valid = true;
            a.heads = row.heads;
            a.tails = row.tails;
            a.beforeCount = a.heads + a.tails;
            a.afterCount = a.heads > a.tails ? a.heads : a.tails;
            uint256 removed = a.beforeCount - a.afterCount;
            uint256 half = uint256(row.beforeBalance) / 2;
            a.refund = removed * half;
            a.pool = removed * (uint256(row.beforeBalance) - half);
            a.dust = a.pool % a.afterCount;
        } else {
            uint256 mask = lo == 0 ? (uint256(1) << e.totalTickets) - 1 : rows[lo - 1].survivors;
            (, a.tails, a.beforeCount) = _sides(e, attemptId, mask);
            a.heads = a.beforeCount - a.tails;
            a.afterCount = a.beforeCount;
        }
    }

    function getNextAction(
        uint256 epochId
    ) external view returns (NextAction action, uint256 expectedNextAttemptId, uint256 executableAt, bytes32 reason) {
        if (epochId == 0) {
            uint256 currentSelling = sellingEpochId;
            if (currentSelling == 0) {
                if (admissionBlocked()) return (NextAction.NONE, 0, 0, "ADMISSION_BLOCKED");
                return (NextAction.OPEN_EPOCH, 0, block.timestamp, "NO_OPEN_EPOCH");
            }
            epochId = currentSelling;
        }

        Epoch storage e = epochs[epochId];
        if (e.status == Status.NONE) return (NextAction.NONE, 0, 0, "UNKNOWN_EPOCH");

        if (e.status == Status.OPEN) {
            if (e.totalTickets == MAX_TICKETS || block.timestamp >= e.closesAt) {
                return (NextAction.CLOSE_EPOCH, 0, block.timestamp, "READY_TO_CLOSE");
            }
            return (NextAction.NONE, 0, e.closesAt, "SELLING");
        }
        if (e.status == Status.LOCKED) {
            if (block.timestamp >= e.requestDeadline) {
                return (NextAction.CANCEL_REQUEST_TIMEOUT, 0, e.requestDeadline, "REQUEST_TIMEOUT");
            }
            if (pending.length >= activeConfig.maxPendingEpochs) {
                return (NextAction.NONE, 0, 0, "PENDING_LIMIT");
            }
            return (NextAction.REQUEST_RANDOMNESS, 0, block.timestamp, "READY_TO_REQUEST");
        }
        if (e.status == Status.RANDOM_PENDING) {
            if (block.timestamp >= e.seedDeadline) {
                return (NextAction.CANCEL_SEED_TIMEOUT, 0, e.seedDeadline, "SEED_TIMEOUT");
            }
            return (NextAction.WAIT_RANDOMNESS, 0, e.seedDeadline, "WAITING_VRF");
        }
        if (e.status == Status.RANDOM_READY) {
            return (NextAction.SETTLE_ATTEMPTS, e.nextAttemptId, block.timestamp, "READY_TO_SETTLE");
        }
        if (e.status == Status.PAYOUT_READY) {
            return (NextAction.FINALIZE_EPOCH, 0, block.timestamp, "READY_TO_FINALIZE");
        }
        return (NextAction.NONE, 0, 0, "TERMINAL");
    }

    function getSystemStatus() external view returns (SystemStatus memory) {
        return
            SystemStatus({
                chainId: DEPLOY_CHAIN_ID,
                ticketPrice: ticketPrice,
                sellingEpochId: sellingEpochId,
                admissionBlocked: admissionBlocked(),
                admissionPaused: admissionPaused,
                hasStall: hasStall(),
                pauseCycle: pauseCycle,
                pendingCount: pending.length,
                activePrincipal: activePrincipal,
                maxActivePrincipal: activeConfig.maxActivePrincipal,
                configVersion: configVersion,
                hasPendingConfig: pendingConfig.exists
            });
    }

    function verifyLedger(uint256 epochId) external view returns (bool) {
        Epoch storage e = _epoch(epochId);
        Ledger storage l = ledgers[epochId];
        Live storage live = lives[epochId];
        uint256 active;
        if (e.status != Status.FINALIZED) {
            uint256 mask = live.mask;
            uint256 n;
            while (mask != 0) {
                mask &= mask - 1;
                ++n;
            }
            if (n != e.liveTickets) return false;
            active = n * live.balance;
        }
        return
            active == l.activeBalance &&
            l.totalDeposited ==
            l.activeBalance +
                l.refundsOutstanding +
                l.prizesOutstanding +
                l.feesOutstanding +
                l.protocolDust +
                l.totalPaidOut;
    }

    // ---- Internal Helpers ----

    function _validateConfig(FutureConfig memory cfg, uint256 price) private view {
        if (
            cfg.treasuryA == address(0) ||
            cfg.treasuryB == address(0) ||
            cfg.treasuryA == cfg.treasuryB ||
            cfg.treasuryA == address(this) ||
            cfg.treasuryB == address(this)
        ) revert InvalidConfig();
        if (cfg.vrfSubscriptionId == 0 || cfg.vrfKeyHash == bytes32(0)) revert InvalidConfig();
        if (cfg.vrfCallbackGasLimit < MIN_CALLBACK_GAS_LIMIT || cfg.vrfCallbackGasLimit > MAX_CALLBACK_GAS_LIMIT) {
            revert InvalidConfig();
        }
        if (cfg.vrfRequestConfirmations == 0 || cfg.vrfRequestConfirmations > MAX_REQUEST_CONFIRMATIONS) {
            revert InvalidConfig();
        }
        if (cfg.maxPendingEpochs == 0 || cfg.maxPendingEpochs > MAX_PENDING_CAP) revert InvalidConfig();
        if (cfg.maxActivePrincipal < price * MIN_TICKETS) revert InvalidConfig();
    }

    function _beginPauseCycle(address actor) private {
        admissionPaused = true;
        uint256 cycle = ++pauseCycle;
        emit AdmissionPauseChanged(cycle, true, actor);
    }

    function _epoch(uint256 epochId) private view returns (Epoch storage e) {
        e = epochs[epochId];
        if (e.status == Status.NONE) revert UnknownEpoch();
    }

    function _open() private returns (uint256 id) {
        assert(sellingEpochId == 0);
        id = nextEpochId++;
        uint256 dayId = block.timestamp / DAY;
        uint64 closesAt = uint64((dayId + 1) * DAY);

        Epoch storage e = epochs[id];
        e.id = id;
        e.price = ticketPrice;
        e.dayId = dayId;
        e.status = Status.OPEN;
        e.rulesHash = RULES_HASH;
        e.configVersion = configVersion;
        e.configHash = activeConfigHash;
        e.treasuryA = activeConfig.treasuryA;
        e.treasuryB = activeConfig.treasuryB;
        e.vrfSubscriptionId = activeConfig.vrfSubscriptionId;
        e.vrfKeyHash = activeConfig.vrfKeyHash;
        e.vrfCallbackGasLimit = activeConfig.vrfCallbackGasLimit;
        e.vrfRequestConfirmations = activeConfig.vrfRequestConfirmations;
        e.vrfNativePayment = activeConfig.vrfNativePayment;
        e.openedAt = uint64(block.timestamp);
        e.closesAt = closesAt;
        e.nextAttemptId = 1;

        sellingEpochId = id;
        emit EpochOpened(id, dayId, closesAt, configVersion);
    }

    function _close(Epoch storage e) private {
        if (e.status != Status.OPEN) revert InvalidState();
        bool full = e.totalTickets == MAX_TICKETS;
        if (!full && block.timestamp < e.closesAt) revert NotClosable();

        if (e.totalTickets < MIN_TICKETS) {
            _cancel(e, CancelReason.UNDER_MINIMUM);
        } else {
            uint64 salesCutoff = full ? uint64(block.timestamp) : e.closesAt;
            e.status = Status.LOCKED;
            e.salesCutoff = salesCutoff;
            e.lockedAt = uint64(block.timestamp);
            e.requestDeadline = uint64(uint256(salesCutoff) + REQUEST_WINDOW);
            emit EpochLocked(e.id, salesCutoff, e.requestDeadline);
        }

        assert(sellingEpochId == e.id);
        sellingEpochId = 0;

        if (!admissionBlocked()) {
            _open();
        }
    }

    function _removePending(Epoch storage e) private {
        uint256 index = pendingIndex[e.id] - 1;
        uint256 lastIndex = pending.length - 1;
        if (index != lastIndex) {
            uint256 last = pending[lastIndex];
            pending[index] = last;
            pendingIndex[last] = index + 1;
        }
        pending.pop();
        delete pendingIndex[e.id];
        // If this request had already crossed R+24h stall threshold, latch admission pause until governance resumes.
        if (block.timestamp >= uint256(e.requestedAt) + ORACLE_STALL_WINDOW) {
            _beginPauseCycle(address(this));
        }
    }

    function _cancel(Epoch storage e, CancelReason reason) private {
        Seat[] storage epochSeats = seats[e.id];
        uint256 len = epochSeats.length;
        uint256 price = e.price;
        for (uint256 i; i < len; ++i) {
            _credit(e.id, epochSeats[i].owner, Kind.REFUND, price);
        }
        lives[e.id].mask = 0;
        Ledger storage l = ledgers[e.id];
        activePrincipal -= l.activeBalance;
        l.activeBalance = 0;
        e.liveTickets = 0;
        e.status = Status.CANCELLED;
        e.cancelReason = reason;
        emit EpochCancelled(e.id, reason);
    }

    function _sides(
        Epoch storage e,
        uint256 attemptId,
        uint256 mask
    ) private view returns (uint256 tailsMask, uint256 tails, uint256 n) {
        Seat[] storage epochSeats = seats[e.id];
        bytes memory preimage = abi.encode(
            DOMAIN,
            DEPLOY_CHAIN_ID,
            address(this),
            RULES_HASH,
            e.seed,
            e.id,
            attemptId,
            uint256(0)
        );
        for (uint256 i; mask >> i != 0; ++i) {
            if (mask & (uint256(1) << i) == 0) continue;
            ++n;
            uint256 ticketId = epochSeats[i].id;
            uint256 side;
            assembly ("memory-safe") {
                mstore(add(preimage, 256), ticketId)
                side := and(keccak256(add(preimage, 32), 256), 1)
            }
            tails += side;
            tailsMask |= side << i;
        }
    }

    function _attempt(Epoch storage e, Live memory live, uint256 n) private returns (uint256) {
        uint256 attemptId = e.nextAttemptId++;
        (uint256 tailsMask, uint256 tails,) = _sides(e, attemptId, live.mask);
        uint256 heads = n - tails;
        bool valid = heads != 0 && tails != 0 && heads != tails;
        if (valid) {
            uint256 survivors = heads > tails ? (live.mask ^ tailsMask) : tailsMask;
            uint256 next = heads > tails ? heads : tails;
            uint256 validRoundId = ++e.validRoundCount;
            validRows[e.id].push(
                Checkpoint(uint128(survivors), live.balance, uint8(heads), uint8(tails), attemptId)
            );
            (uint256 refundTotal, uint256 pool, uint256 dust) = _allocateRound(
                e.id,
                live,
                survivors,
                n - next,
                next
            );
            emit RoundSettled(
                e.id,
                attemptId,
                validRoundId,
                n,
                next,
                heads,
                tails,
                refundTotal,
                pool,
                dust
            );
            n = next;
        } else {
            ++e.invalidAttemptCount;
            emit AttemptInvalidated(e.id, attemptId, heads, tails, n);
        }
        return n;
    }

    function _allocateRound(
        uint256 epochId,
        Live memory live,
        uint256 survivors,
        uint256 removed,
        uint256 next
    ) private returns (uint256 refundTotal, uint256 pool, uint256 dust) {
        uint256 bal = live.balance;
        uint256 refundPerTicket = bal / 2;
        refundTotal = removed * refundPerTicket;
        pool = removed * (bal - refundPerTicket);
        dust = pool % next;

        uint256 removedMask = live.mask ^ survivors;
        Seat[] storage epochSeats = seats[epochId];
        for (uint256 i; removedMask >> i != 0; ++i) {
            if (removedMask & (uint256(1) << i) != 0) {
                _credit(epochId, epochSeats[i].owner, Kind.REFUND, refundPerTicket);
            }
        }

        live.mask = uint128(survivors);
        live.balance = uint128(bal + (pool / next));

        Ledger storage l = ledgers[epochId];
        uint256 removedFromActive = refundTotal + dust;
        activePrincipal -= removedFromActive;
        retainedDust += dust;
        l.activeBalance -= removedFromActive;
        l.protocolDust += dust;
    }

    function _credit(uint256 epochId, address beneficiary, Kind kind, uint256 amount) private {
        if (amount == 0) return;
        PackedCredit storage c = credits[epochId][beneficiary][kind];
        outstandingLiabilities += amount;
        c.accrued += uint128(amount);
        _updateOutstanding(ledgers[epochId], kind, amount, true);
        if (kind == Kind.REFUND) {
            emit RefundAccrued(epochId, beneficiary, amount);
        } else {
            emit PayoutAccrued(epochId, beneficiary, kind, amount);
        }
    }

    function _tryPayment(uint256 epochId, address beneficiary, Kind kind) private {
        PackedCredit memory c = credits[epochId][beneficiary][kind];
        uint256 amount = uint256(c.accrued) - uint256(c.paid);
        if (amount == 0) return;
        try this.attemptFinalPayment{gas: FINAL_PAYOUT_GAS_LIMIT}(epochId, beneficiary, kind) {} catch {
            emit PayoutFailed(epochId, beneficiary, kind, amount);
        }
    }

    function _pay(uint256 epochId, address beneficiary, Kind kind) private returns (uint256 amount) {
        PackedCredit storage c = credits[epochId][beneficiary][kind];
        amount = uint256(c.accrued) - uint256(c.paid);
        if (amount == 0) revert NothingToClaim();

        outstandingLiabilities -= amount;
        accountedBacking -= amount;
        c.paid = c.accrued;

        Ledger storage l = ledgers[epochId];
        _updateOutstanding(l, kind, amount, false);
        l.totalPaidOut += amount;

        uint256 ownerBefore = token.balanceOf(beneficiary);
        uint256 backingBefore = actualTokenBacking();
        if (!_safeTransfer(beneficiary, amount)) revert TokenTransferFailed();
        if (
            token.balanceOf(beneficiary) != ownerBefore + amount ||
            actualTokenBacking() + amount != backingBefore
        ) revert InexactTokenTransfer();

        if (kind == Kind.REFUND) {
            emit RefundPaid(epochId, beneficiary, amount);
        } else {
            emit PayoutPaid(epochId, beneficiary, kind, amount);
        }
    }

    function _updateOutstanding(Ledger storage l, Kind kind, uint256 delta, bool add) private {
        if (kind == Kind.REFUND) {
            l.refundsOutstanding = add ? l.refundsOutstanding + delta : l.refundsOutstanding - delta;
        } else if (kind == Kind.PRIZE) {
            l.prizesOutstanding = add ? l.prizesOutstanding + delta : l.prizesOutstanding - delta;
        } else {
            l.feesOutstanding = add ? l.feesOutstanding + delta : l.feesOutstanding - delta;
        }
    }

    function _safeTransfer(address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeWithSelector(IERC20Minimal.transfer.selector, to, amount)
        );
        return ok && (data.length == 0 || (data.length >= 32 && abi.decode(data, (bool))));
    }

    function _safeTransferFrom(address from, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeWithSelector(IERC20Minimal.transferFrom.selector, from, to, amount)
        );
        return ok && (data.length == 0 || (data.length >= 32 && abi.decode(data, (bool))));
    }
}
