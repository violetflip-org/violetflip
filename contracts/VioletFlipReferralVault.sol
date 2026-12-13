// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IERC20Minimal, IVioletFlipCore} from "./IVioletFlipCore.sol";

interface IVioletFlipCoreToken {
    function token() external view returns (address);
}

/// @title VioletFlipReferralVault
/// @notice Non-custodial, immutable on-chain referral registry and T+0 USDC fee-sharing vault for VioletFlipCore.
/// @dev Receives Treasury A protocol fees from VioletFlipCore, accounts eligible referrer rewards per finalized epoch,
///      and allows permissionless T+0 USDC claims. Governance (Safe multisig) may only schedule 48h-timelocked policy
///      updates, set optional upward VIP partner boosts, withdraw accounted protocol surplus, and rescue non-USDC tokens.
///      Governance can NEVER withdraw or touch referrer claimable balances.
contract VioletFlipReferralVault {
    // ---- Constants ----
    uint256 public constant BPS = 10_000;
    uint64 public constant POLICY_TIMELOCK_DELAY = 48 hours;
    uint256 public constant MAX_BATCH_SETTLE = 20;

    // ---- Immutables ----
    IVioletFlipCore public immutable core;
    IERC20Minimal public immutable usdc;
    address public immutable governance;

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

    // ---- Structs ----
    struct Policy {
        uint16 seasonShareBps;    // Portion of Treasury A shared during full window (0..10000; 10000 = 100% of A = 50% total fees)
        uint64 fullWindowSeconds; // Full-share duration from player binding timestamp (e.g. 180 days)
        uint16 tailRateBps;       // Tail multiplier after full window (0..10000; 3000 = 30% of seasonShare)
    }

    struct PendingPolicy {
        Policy policy;
        uint64 proposedAt;
        uint64 activateAfter;
        bool exists;
    }

    // ---- Policy State ----
    uint256 public policyVersion = 1;
    Policy private activePolicy;
    PendingPolicy private pendingPolicy;

    // Optional upward-only VIP boost for strategic KOLs or Mini-Game Studios (0..10000).
    // Effective share = max(activePolicy.seasonShareBps, partnerBoostBps[referrer]).
    mapping(address => uint16) public partnerBoostBps;

    // ---- Referral Registry ----
    mapping(address => address) public referrerOf;
    mapping(address => uint64) public boundAt;
    mapping(address => uint32) public referredUsersCount;

    // ---- Accounting State ----
    mapping(uint256 => bool) public epochSettled;
    mapping(uint256 => uint256) public epochFeeReceived;
    mapping(uint256 => uint256) public epochDistributed;
    mapping(uint256 => uint256) public epochSurplus;

    mapping(address => uint256) public claimable;
    mapping(address => uint256) public totalEarned;
    mapping(address => uint256) public totalClaimed;

    uint256 public totalClaimable;
    uint256 public protocolSurplus;

    // ---- Events ----
    event ReferrerBound(address indexed player, address indexed referrer, uint64 boundAt);
    event EpochSettled(uint256 indexed epochId, uint256 feeReceived, uint256 distributed, uint256 surplus);
    event RewardsClaimed(address indexed referrer, uint256 amount);
    event PolicyScheduled(
        uint256 indexed nextVersion,
        uint16 seasonShareBps,
        uint64 fullWindowSeconds,
        uint16 tailRateBps,
        uint64 activateAfter
    );
    event PolicyCancelled(uint256 indexed cancelledAtVersion);
    event PolicyActivated(
        uint256 indexed version,
        uint16 seasonShareBps,
        uint64 fullWindowSeconds,
        uint16 tailRateBps
    );
    event PartnerBoostUpdated(address indexed partner, uint16 boostBps);
    event SurplusWithdrawn(address indexed to, uint256 amount);
    event UnsolicitedUsdcSwept(address indexed to, uint256 amount);
    event TokenRescued(address indexed token, address indexed to, uint256 amount);

    // ---- Errors ----
    error Reentrancy();
    error OnlyGovernance();
    error InvalidAddress();
    error InvalidCore();
    error InvalidPolicy();
    error SelfReferralForbidden();
    error AlreadyBound();
    error EpochAlreadySettled();
    error EpochNotFinalized();
    error EpochNotRoutedToVault();
    error EmptyEpoch();
    error TicketCountMismatch();
    error FeeNotPaid();
    error BackingInsufficient();
    error NothingToClaim();
    error ExceedsSurplus();
    error NoPendingPolicy();
    error TimelockNotElapsed();
    error BatchTooLarge();
    error CannotRescueUsdc();
    error TokenTransferFailed();

    constructor(
        address core_,
        address governance_,
        uint16 initialSeasonShareBps_,
        uint64 initialFullWindowSeconds_,
        uint16 initialTailRateBps_
    ) {
        if (core_ == address(0) || core_.code.length == 0) revert InvalidCore();
        if (governance_ == address(0) || governance_ == address(this)) revert InvalidAddress();
        if (initialSeasonShareBps_ > BPS || initialTailRateBps_ > BPS) revert InvalidPolicy();

        IVioletFlipCore c = IVioletFlipCore(core_);
        address tokenAddr = IVioletFlipCoreToken(core_).token();
        if (tokenAddr == address(0) || tokenAddr.code.length == 0) revert InvalidCore();

        core = c;
        usdc = IERC20Minimal(tokenAddr);
        governance = governance_;

        activePolicy = Policy({
            seasonShareBps: initialSeasonShareBps_,
            fullWindowSeconds: initialFullWindowSeconds_,
            tailRateBps: initialTailRateBps_
        });

        emit PolicyActivated(1, initialSeasonShareBps_, initialFullWindowSeconds_, initialTailRateBps_);
    }

    // ---- Player Referral Binding ----

    /// @notice Permanently bind msg.sender to a referrer address. One-time, irreversible, self-referral forbidden.
    function bind(address referrer) external {
        if (referrer == address(0)) revert InvalidAddress();
        if (referrer == msg.sender) revert SelfReferralForbidden();
        if (referrerOf[msg.sender] != address(0)) revert AlreadyBound();

        uint64 ts = uint64(block.timestamp);
        referrerOf[msg.sender] = referrer;
        boundAt[msg.sender] = ts;
        referredUsersCount[referrer] += 1;

        emit ReferrerBound(msg.sender, referrer, ts);
    }

    // ---- Permissionless T+0 Epoch Settlement ----

    /// @notice Settle a single finalized epoch whose Treasury A is this vault. Callable by Keeper or anyone.
    function settleEpoch(uint256 epochId) external nonReentrant {
        _settleEpoch(epochId);
    }

    /// @notice Batch-settle multiple finalized epochs in a single transaction (max 20 per call).
    function settleEpochs(uint256[] calldata epochIds) external nonReentrant {
        uint256 len = epochIds.length;
        if (len == 0 || len > MAX_BATCH_SETTLE) revert BatchTooLarge();
        for (uint256 i; i < len; ++i) {
            if (!epochSettled[epochIds[i]]) {
                _settleEpoch(epochIds[i]);
            }
        }
    }

    function _settleEpoch(uint256 epochId) internal {
        if (epochSettled[epochId]) revert EpochAlreadySettled();

        IVioletFlipCore.Epoch memory e = core.getEpoch(epochId);
        if (e.status != IVioletFlipCore.Status.FINALIZED) revert EpochNotFinalized();
        if (e.treasuryA != address(this)) revert EpochNotRoutedToVault();
        if (e.totalTickets == 0) revert EmptyEpoch();

        IVioletFlipCore.Credit memory feeCredit = core.getCredit(
            epochId,
            address(this),
            IVioletFlipCore.Kind.FEE
        );
        // Auto-pull fallback in case Core's best-effort _tryPayment left feeA unpaid.
        if (feeCredit.outstanding > 0) {
            core.payOutstanding(epochId, address(this), IVioletFlipCore.Kind.FEE);
            feeCredit = core.getCredit(epochId, address(this), IVioletFlipCore.Kind.FEE);
        }
        if (feeCredit.outstanding != 0) revert FeeNotPaid();

        uint256 feeA = feeCredit.paid;
        epochSettled[epochId] = true;
        epochFeeReceived[epochId] = feeA;

        if (feeA == 0) {
            emit EpochSettled(epochId, 0, 0, 0);
            return;
        }

        IVioletFlipCore.Ticket[] memory tickets = core.getTicketsPage(epochId, 0, e.totalTickets);
        if (tickets.length != e.totalTickets) revert TicketCountMismatch();

        Policy memory pol = activePolicy;
        uint256 totalTickets = e.totalTickets;
        uint256 denom = totalTickets * BPS * BPS;
        uint256 distributed;

        for (uint256 i; i < totalTickets; ++i) {
            address owner = tickets[i].owner;
            address ref = referrerOf[owner];
            if (ref == address(0)) continue;

            uint64 bAt = boundAt[owner];
            // Strictly reject bindings created after the epoch locked.
            if (bAt == 0 || bAt > e.lockedAt) continue;

            uint256 shareBps = pol.seasonShareBps;
            uint256 boost = partnerBoostBps[ref];
            if (boost > shareBps) {
                shareBps = boost;
            }

            uint256 age = uint256(e.lockedAt) - uint256(bAt);
            uint256 timeFactorBps = age <= uint256(pol.fullWindowSeconds) ? BPS : uint256(pol.tailRateBps);

            uint256 reward = (feeA * shareBps * timeFactorBps) / denom;
            if (reward > 0) {
                claimable[ref] += reward;
                totalEarned[ref] += reward;
                distributed += reward;
            }
        }

        uint256 surplus = feeA - distributed;
        totalClaimable += distributed;
        protocolSurplus += surplus;
        epochDistributed[epochId] = distributed;
        epochSurplus[epochId] = surplus;

        // Hard solvency invariant: Vault USDC balance must always cover all referrer claimables + surplus.
        if (usdc.balanceOf(address(this)) < totalClaimable + protocolSurplus) {
            revert BackingInsufficient();
        }

        emit EpochSettled(epochId, feeA, distributed, surplus);
    }

    // ---- T+0 Referrer / Partner Self-Claim ----

    /// @notice Claim all accumulated USDC rewards immediately (T+0 pull model).
    function claim() external nonReentrant returns (uint256 amount) {
        amount = claimable[msg.sender];
        if (amount == 0) revert NothingToClaim();

        claimable[msg.sender] = 0;
        totalClaimable -= amount;
        totalClaimed[msg.sender] += amount;

        if (!_safeTransfer(address(usdc), msg.sender, amount)) revert TokenTransferFailed();

        emit RewardsClaimed(msg.sender, amount);
    }

    // ---- Governance (Safe Multisig Only) ----

    /// @notice Schedule a future policy update with a mandatory 48h timelock so referrers are protected against stealth changes.
    function schedulePolicy(
        uint16 seasonShareBps_,
        uint64 fullWindowSeconds_,
        uint16 tailRateBps_
    ) external onlyGovernance {
        if (seasonShareBps_ > BPS || tailRateBps_ > BPS) revert InvalidPolicy();
        uint64 activateAfter = uint64(block.timestamp) + POLICY_TIMELOCK_DELAY;
        pendingPolicy = PendingPolicy({
            policy: Policy({
                seasonShareBps: seasonShareBps_,
                fullWindowSeconds: fullWindowSeconds_,
                tailRateBps: tailRateBps_
            }),
            proposedAt: uint64(block.timestamp),
            activateAfter: activateAfter,
            exists: true
        });
        emit PolicyScheduled(policyVersion + 1, seasonShareBps_, fullWindowSeconds_, tailRateBps_, activateAfter);
    }

    function cancelPendingPolicy() external onlyGovernance {
        if (!pendingPolicy.exists) revert NoPendingPolicy();
        delete pendingPolicy;
        emit PolicyCancelled(policyVersion);
    }

    function activatePolicy() external onlyGovernance {
        PendingPolicy memory pp = pendingPolicy;
        if (!pp.exists) revert NoPendingPolicy();
        if (block.timestamp < pp.activateAfter) revert TimelockNotElapsed();

        activePolicy = pp.policy;
        policyVersion += 1;
        delete pendingPolicy;

        emit PolicyActivated(
            policyVersion,
            pp.policy.seasonShareBps,
            pp.policy.fullWindowSeconds,
            pp.policy.tailRateBps
        );
    }

    /// @notice Set an upward-only VIP share boost for a specific KOL or Mini-Game Studio (0 resets to global policy).
    function setPartnerBoost(address partner, uint16 boostBps) external onlyGovernance {
        if (partner == address(0)) revert InvalidAddress();
        if (boostBps > BPS) revert InvalidPolicy();
        partnerBoostBps[partner] = boostBps;
        emit PartnerBoostUpdated(partner, boostBps);
    }

    /// @notice Withdraw only accounted protocol surplus (unreferred traffic + decay/season retention). Never touches totalClaimable.
    function withdrawSurplus(address to, uint256 amount) external onlyGovernance nonReentrant {
        if (to == address(0)) revert InvalidAddress();
        if (amount == 0 || amount > protocolSurplus) revert ExceedsSurplus();

        protocolSurplus -= amount;
        if (usdc.balanceOf(address(this)) < totalClaimable + protocolSurplus + amount) {
            revert BackingInsufficient();
        }
        if (!_safeTransfer(address(usdc), to, amount)) revert TokenTransferFailed();

        emit SurplusWithdrawn(to, amount);
    }

    /// @notice Sweep unsolicited USDC sent directly to the vault outside of accounted claimables and surplus.
    function sweepUnsolicitedUsdc(address to) external onlyGovernance nonReentrant returns (uint256 swept) {
        if (to == address(0)) revert InvalidAddress();
        swept = unsolicitedUsdc();
        if (swept == 0) revert NothingToClaim();
        if (!_safeTransfer(address(usdc), to, swept)) revert TokenTransferFailed();
        emit UnsolicitedUsdcSwept(to, swept);
    }

    /// @notice Rescue accidentally sent non-USDC ERC-20 tokens. Strictly forbids touching USDC.
    function rescueToken(address tokenAddr, address to, uint256 amount) external onlyGovernance nonReentrant {
        if (tokenAddr == address(usdc)) revert CannotRescueUsdc();
        if (tokenAddr == address(0) || to == address(0)) revert InvalidAddress();
        if (amount == 0) revert NothingToClaim();
        if (!_safeTransfer(tokenAddr, to, amount)) revert TokenTransferFailed();
        emit TokenRescued(tokenAddr, to, amount);
    }

    // ---- View Helpers ----

    function getPolicy() external view returns (Policy memory) {
        return activePolicy;
    }

    function getPendingPolicy() external view returns (PendingPolicy memory) {
        return pendingPolicy;
    }

    function unsolicitedUsdc() public view returns (uint256) {
        uint256 bal = usdc.balanceOf(address(this));
        uint256 accounted = totalClaimable + protocolSurplus;
        return bal > accounted ? bal - accounted : 0;
    }

    function getReferrerStats(address referrer)
        external
        view
        returns (
            uint256 claimableAmount,
            uint256 earnedTotal,
            uint256 claimedTotal,
            uint32 referredUsers,
            uint16 effectiveShareBps
        )
    {
        uint16 share = activePolicy.seasonShareBps;
        uint16 boost = partnerBoostBps[referrer];
        if (boost > share) share = boost;
        return (
            claimable[referrer],
            totalEarned[referrer],
            totalClaimed[referrer],
            referredUsersCount[referrer],
            share
        );
    }

    function getPlayerBinding(address player)
        external
        view
        returns (address referrer, uint64 boundTimestamp, bool isBound)
    {
        referrer = referrerOf[player];
        boundTimestamp = boundAt[player];
        isBound = referrer != address(0);
    }

    function previewEpochSettlement(uint256 epochId)
        external
        view
        returns (
            bool canSettle,
            uint256 feeA,
            uint256 estimatedDistributed,
            uint256 estimatedSurplus,
            uint256 eligibleTickets
        )
    {
        if (epochSettled[epochId]) return (false, epochFeeReceived[epochId], epochDistributed[epochId], epochSurplus[epochId], 0);
        IVioletFlipCore.Epoch memory e = core.getEpoch(epochId);
        if (e.status != IVioletFlipCore.Status.FINALIZED || e.treasuryA != address(this) || e.totalTickets == 0) {
            return (false, 0, 0, 0, 0);
        }
        IVioletFlipCore.Credit memory feeCredit = core.getCredit(epochId, address(this), IVioletFlipCore.Kind.FEE);
        feeA = feeCredit.accrued;
        if (feeA == 0) return (true, 0, 0, 0, 0);

        IVioletFlipCore.Ticket[] memory tickets = core.getTicketsPage(epochId, 0, e.totalTickets);
        Policy memory pol = activePolicy;
        uint256 denom = uint256(e.totalTickets) * BPS * BPS;

        for (uint256 i; i < tickets.length; ++i) {
            address owner = tickets[i].owner;
            address ref = referrerOf[owner];
            uint64 bAt = boundAt[owner];
            if (ref == address(0) || bAt == 0 || bAt > e.lockedAt) continue;

            eligibleTickets += 1;
            uint256 shareBps = pol.seasonShareBps;
            uint256 boost = partnerBoostBps[ref];
            if (boost > shareBps) shareBps = boost;

            uint256 age = uint256(e.lockedAt) - uint256(bAt);
            uint256 timeFactorBps = age <= uint256(pol.fullWindowSeconds) ? BPS : uint256(pol.tailRateBps);
            estimatedDistributed += (feeA * shareBps * timeFactorBps) / denom;
        }
        estimatedSurplus = feeA - estimatedDistributed;
        return (true, feeA, estimatedDistributed, estimatedSurplus, eligibleTickets);
    }

    function _safeTransfer(address tokenAddr, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory data) = tokenAddr.call(
            abi.encodeWithSelector(IERC20Minimal.transfer.selector, to, amount)
        );
        return ok && (data.length == 0 || (data.length >= 32 && abi.decode(data, (bool))));
    }
}
