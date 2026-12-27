// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {JuvantiaRevenueDistributor} from "../JuvantiaRevenueDistributor.sol";
import {PaymentSettlement} from "../PaymentSettlement.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

/// @notice Gaming clan implementation with shared treasury, 100,000 APU-points scale, and zero-delay governance thresholds.
contract Syndicate is Initializable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Checkpoints for Checkpoints.Trace208;

    enum PresetType {
        DominantLeadership, // 0: W(Gk) = 2^(k-1), G1=1..G6=32
        DemocraticMass // 1: Moderate: G1=1, G2=2, G3=3, G4=4, G5=6, G6=8
    }

    enum ActionType {
        AddMember,
        KickMember,
        ChangeGrade,
        ReplacePrimus,
        SetLimits,
        Spend
    }

    enum CollectionStatus {
        None,
        Active,
        Completed,
        Cancelled
    }

    struct GovernanceAction {
        ActionType actionType;
        address target;
        uint8 grade;
        uint256 forVotes;
        bool executed;
    }

    struct Collection {
        uint256 id;
        uint256 targetAmount;
        uint256 collectedAmount;
        uint256 memberCount;
        uint256 paidCount;
        CollectionStatus status;
        bytes32 purpose;
    }

    uint8 public constant GRADE_COUNT = 6;
    uint8 public constant PRIMUS_REQUIRED_GRADE = 6;
    uint8 public constant PRIMUS_GRADE = 255; // Backward-compatibility alias

    IERC20 public paymentToken;
    address public primus;
    address public admin;
    address public tribunal;
    PresetType public presetType;
    uint8 public gradeCount;
    uint256 public totalWeight;

    uint256 public pettyLimit;
    uint256 public majorLimit;

    mapping(address => bool) public isMember;
    mapping(address => uint256) public memberWeights;
    mapping(address => uint8) public memberGrades;
    address[] public members;
    mapping(address => uint256) private memberIndex;
    mapping(address => uint8) public invitations; // candidate => grade invited to

    uint256 public actionCount;
    mapping(uint256 => GovernanceAction) public actions;
    mapping(uint256 => mapping(address => bool)) public hasVotedAction;

    uint256 public collectionCount;
    uint256 public activeCollectionId;
    uint256 public lockedCollectionFunds;
    mapping(uint256 => Collection) public collections;
    mapping(uint256 => mapping(address => uint256)) public collectionQuotas;
    mapping(uint256 => mapping(address => bool)) public hasPaidQuota;
    mapping(uint256 => mapping(address => bool)) public hasRefunded;

    JuvantiaRevenueDistributor public revenueDistributor;
    uint256 private settlementNonce;
    mapping(uint256 => uint256) public collectionRevision;
    mapping(uint256 => uint256) public collectionOpenedAt;
    mapping(uint256 => bytes32) public collectionCategory;
    mapping(uint256 => bytes32) public collectionRefundCategory;

    // Appended governance state. Snapshot weights include membership incarnation so an
    // account cannot leave/rejoin to reuse an earlier membership's voting entitlement.
    struct ActionRules {
        uint48 snapshot;
        uint16 threshold;
        address excluded;
        uint32 leadership;
        uint256 eligibleWeight;
        uint256 targetVersion;
    }

    mapping(uint256 => ActionRules) private actionRules;
    mapping(address => Checkpoints.Trace208) private votingHistory;
    mapping(address => uint200) private membershipIncarnation;
    mapping(address => uint256) private memberVersion;
    uint48 private votingClock;
    uint32 private leadershipVersion;
    mapping(uint256 => bytes) private actionPayloads;

    error StaleAction();
    error IneligibleVoter();
    error InvalidParam();
    error BadState();
    error InvalidMember();
    error ChargesDeferred();

    event PrimusChanged(address indexed oldPrimus, address indexed newPrimus);
    event SpendingLimitsChanged(uint256 pettyLimit, uint256 majorLimit);
    event AdminSet(address indexed oldAdmin, address indexed newAdmin);
    event TribunalSet(address indexed oldTribunal, address indexed newTribunal);
    event JudicialPaymentSeized(address indexed recipient, uint256 amount);
    event JudicialTokenSeized(address indexed token, address indexed recipient, uint256 amount);
    event MemberAdded(address indexed member, uint8 grade, uint256 weight);
    event MemberRemoved(address indexed member, uint256 burnedWeight);
    event GradeChanged(address indexed member, uint8 newGrade, uint256 newWeight);
    event InvitationSent(address indexed invitee, uint8 grade);
    event InvitationAccepted(address indexed invitee, uint8 grade);
    event InvitationDeclined(address indexed invitee);
    event InvitationCancelled(address indexed invitee);
    event OperatingDeposit(address indexed payer, bytes32 indexed referenceId, uint256 amount);
    event OperatingSpent(address indexed recipient, bytes32 indexed referenceId, uint256 amount);
    event DeviceRevenueReceived(address indexed assetToken, uint256 amount);
    event ActionProposed(
        uint256 indexed actionId, ActionType indexed actionType, address indexed target, uint8 grade, address proposer
    );
    event ActionVoted(uint256 indexed actionId, address indexed voter, uint256 weight);
    event ActionExecuted(uint256 indexed actionId, ActionType indexed actionType, address indexed target);
    event CollectionStarted(
        uint256 indexed collectionId, uint256 targetAmount, bytes32 indexed purpose, uint256 memberCount
    );
    event QuotaPaid(uint256 indexed collectionId, address indexed member, uint256 amount);
    event CollectionCompleted(uint256 indexed collectionId, uint256 totalCollected);
    event CollectionCancelled(uint256 indexed collectionId, uint256 totalCollected);
    event RefundClaimed(uint256 indexed collectionId, address indexed member, uint256 amount);

    struct SyndicateInitParams {
        address token;
        address distributor;
        address primus;
        PresetType preset;
        uint8 grades;
        address[] members;
        uint8[] memberGrades;
        uint256 pettyLimit;
        uint256 majorLimit;
        address admin;
        address tribunal;
    }

    modifier onlyPrimus() {
        require(msg.sender == primus, "Only primus");
        _;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert IneligibleVoter();
        _;
    }

    modifier onlyTribunal() {
        require(msg.sender == tribunal && tribunal != address(0), "Only tribunal");
        _;
    }

    modifier onlyMember() {
        if (!isMember[msg.sender]) revert IneligibleVoter();
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(SyndicateInitParams calldata params) external initializer {
        if (params.token.code.length == 0 || params.primus == address(0) || params.admin == address(0)) {
            revert InvalidParam();
        }
        if (params.grades != GRADE_COUNT || uint8(params.preset) > 1) revert InvalidParam();
        if (params.members.length != params.memberGrades.length) revert InvalidParam();

        paymentToken = IERC20(params.token);
        if (address(JuvantiaRevenueDistributor(params.distributor).revenueToken()) != params.token) {
            revert InvalidParam();
        }
        revenueDistributor = JuvantiaRevenueDistributor(params.distributor);
        primus = params.primus;
        admin = params.admin;
        tribunal = params.tribunal;
        presetType = params.preset;
        gradeCount = GRADE_COUNT;

        if (params.pettyLimit == 0 || params.majorLimit < params.pettyLimit) revert InvalidParam();
        pettyLimit = params.pettyLimit;
        majorLimit = params.majorLimit;

        // Register Primus as initial member holding Grade 6
        uint256 primusWeight = getWeightForGrade(PRIMUS_REQUIRED_GRADE);
        isMember[params.primus] = true;
        memberGrades[params.primus] = PRIMUS_REQUIRED_GRADE;
        memberWeights[params.primus] = primusWeight;
        totalWeight = primusWeight;

        memberIndex[params.primus] = 0;
        members.push(params.primus);
        membershipIncarnation[params.primus] = 1;
        memberVersion[params.primus] = 1;
        leadershipVersion = 1;
        _recordVotingWeight(params.primus);

        emit PrimusChanged(address(0), params.primus);
        emit MemberAdded(params.primus, PRIMUS_REQUIRED_GRADE, primusWeight);

        // Register initial starting members if provided
        for (uint256 i = 0; i < params.members.length; i++) {
            _addMember(params.members[i], params.memberGrades[i]);
        }
    }

    function memberCount() external view returns (uint256) {
        return members.length;
    }

    /// @notice Returns weight for a grade according to clan preset. Primus holds Grade 6.
    function getWeightForGrade(uint8 grade) public view returns (uint256) {
        if (grade == PRIMUS_GRADE) {
            grade = PRIMUS_REQUIRED_GRADE;
        }

        require(grade >= 1 && grade <= GRADE_COUNT, "Invalid grade");
        if (presetType == PresetType.DominantLeadership) {
            return 1 << (grade - 1); // G1=1, G2=2, G3=4, G4=8, G5=16, G6=32
        } else {
            // DemocraticMass (Moderate): G1=1, G2=2, G3=3, G4=4, G5=6, G6=8
            return grade <= 4 ? grade : uint256(grade) * 2 - 4;
        }
    }

    /// @notice Returns admission threshold in basis points (10000 = 100.00%).
    function getAdmissionThreshold(uint8 grade) public pure returns (uint256) {
        if (grade <= 2) return 0; // G1, G2: Primus unilateral
        if (grade == 3) return 5_000; // G3: 50.0%
        if (grade == 4) return 5_500; // G4: 55.0%
        if (grade == 5) return 6_000; // G5: 60.0%
        return 6_667; // G6: 66.67% (2/3)
    }

    /// @notice Returns kick threshold in basis points (10000 = 100.00%).
    function getKickThreshold(uint8 grade) public pure returns (uint256) {
        if (grade == 1) return 5_001; // G1: > 50.0% (simple majority)
        if (grade == 2) return 5_000; // G2: 50.0%
        if (grade == 3) return 5_500; // G3: 55.0%
        if (grade == 4) return 6_000; // G4: 60.0%
        if (grade == 5) return 6_667; // G5: 66.67% (2/3)
        return 8_000; // G6: 80.0% (4/5)
    }

    /// @notice Normalized APU-points on the fixed 100,000 total clan scale.
    function pointsOf(address member) public view returns (uint256) {
        if (!isMember[member] || totalWeight == 0) return 0;
        return Math.mulDiv(memberWeights[member], 100_000, totalWeight);
    }

    /// @notice Share basis points (where 10,000 = 100.00%).
    function shareOf(address member) public view returns (uint256) {
        if (!isMember[member] || totalWeight == 0) return 0;
        return Math.mulDiv(memberWeights[member], 10_000, totalWeight);
    }

    /// @notice Issue an invitation directly if admission threshold is 0 (G1 or G2). Higher grades require action proposal.
    /// Candidate must accept onchain via acceptInvitation().
    function inviteMember(address newMember, uint8 grade) public onlyPrimus {
        require(getAdmissionThreshold(grade) == 0, "Higher grades require voting action");
        if (newMember == address(0) || newMember == address(this) || isMember[newMember]) revert InvalidMember();
        if (grade < 1 || grade > GRADE_COUNT) revert InvalidParam();

        invitations[newMember] = grade;
        ++memberVersion[newMember];
        emit InvitationSent(newMember, grade);
    }

    /// @notice Backward-compatible alias for inviteMember.
    function addMember(address newMember, uint8 grade) external onlyPrimus {
        inviteMember(newMember, grade);
    }

    /// @notice Candidate confirms and accepts the pending invitation with their own onchain transaction/signature.
    function acceptInvitation() external {
        uint8 grade = invitations[msg.sender];
        if (grade == 0) revert BadState();
        delete invitations[msg.sender];

        _addMember(msg.sender, grade);
        emit InvitationAccepted(msg.sender, grade);
    }

    /// @notice Candidate explicitly declines the invitation.
    function declineInvitation() external {
        if (invitations[msg.sender] == 0) revert BadState();
        delete invitations[msg.sender];
        ++memberVersion[msg.sender];
        emit InvitationDeclined(msg.sender);
    }

    /// @notice Primus cancels a pending invitation.
    function cancelInvitation(address invitee) external onlyPrimus {
        if (invitations[invitee] == 0) revert BadState();
        delete invitations[invitee];
        ++memberVersion[invitee];
        emit InvitationCancelled(invitee);
    }

    function _addMember(address newMember, uint8 grade) internal {
        require(activeCollectionId == 0, "Active collection in progress");
        if (newMember == address(0) || newMember == address(this) || isMember[newMember]) revert InvalidMember();
        if (grade < 1 || grade > GRADE_COUNT) revert InvalidParam();

        uint256 weight = getWeightForGrade(grade);
        isMember[newMember] = true;
        memberGrades[newMember] = grade;
        memberWeights[newMember] = weight;
        totalWeight += weight;
        ++membershipIncarnation[newMember];
        ++memberVersion[newMember];
        _recordVotingWeight(newMember);

        memberIndex[newMember] = members.length;
        members.push(newMember);

        emit MemberAdded(newMember, grade, weight);
    }

    /// @notice Remove a member: self-exit always allowed; Primus kick allowed if Primus alone meets threshold.
    function removeMember(address member) external {
        if (!isMember[member] || member == primus) revert InvalidMember();

        if (msg.sender == member) {
            _removeMember(member);
            return;
        }

        if (msg.sender != primus) revert IneligibleVoter();
        uint256 kickThreshold = getKickThreshold(memberGrades[member]);
        uint256 eligibleWeight = totalWeight - memberWeights[member];

        require(
            _meetsThreshold(memberWeights[primus], eligibleWeight, kickThreshold),
            "Threshold not met, requires voting action"
        );

        _removeMember(member);
    }

    function _removeMember(address member) internal {
        require(activeCollectionId == 0, "Active collection in progress");
        if (!isMember[member] || member == primus) revert InvalidMember();
        uint256 weight = memberWeights[member];
        totalWeight -= weight;
        delete memberWeights[member];
        delete memberGrades[member];
        delete isMember[member];
        ++membershipIncarnation[member];
        ++memberVersion[member];
        _recordVotingWeight(member);

        // O(1) swap and pop
        uint256 idx = memberIndex[member];
        uint256 lastIdx = members.length - 1;
        if (idx != lastIdx) {
            address lastMember = members[lastIdx];
            members[idx] = lastMember;
            memberIndex[lastMember] = idx;
        }
        members.pop();
        delete memberIndex[member];

        emit MemberRemoved(member, weight);
    }

    /// @notice Immediate Primus grade change only when that vote meets the same governed threshold.
    function changeGrade(address member, uint8 newGrade) external onlyPrimus {
        uint256 actionId = _proposeAction(ActionType.ChangeGrade, member, newGrade);
        require(actions[actionId].executed, "Threshold not met, requires voting action");
    }

    function _changeGrade(address member, uint8 newGrade) internal {
        require(activeCollectionId == 0, "Active collection in progress");
        if (member == primus || !isMember[member]) revert InvalidMember();
        if (newGrade < 1 || newGrade > GRADE_COUNT || memberGrades[member] == newGrade) revert InvalidParam();

        uint256 oldWeight = memberWeights[member];
        uint256 newWeight = getWeightForGrade(newGrade);

        totalWeight = totalWeight - oldWeight + newWeight;
        memberGrades[member] = newGrade;
        memberWeights[member] = newWeight;
        ++memberVersion[member];
        _recordVotingWeight(member);

        emit GradeChanged(member, newGrade, newWeight);
    }

    /// @notice Voluntary handover of Primus mantle by the current Primus. New Primus must be Grade 6.
    function setPrimus(address newPrimus) external onlyPrimus {
        _setPrimus(newPrimus);
    }

    function _setPrimus(address newPrimus) internal {
        if (newPrimus == address(0) || newPrimus == address(this) || newPrimus == primus) revert InvalidParam();
        if (!isMember[newPrimus] || memberGrades[newPrimus] != PRIMUS_REQUIRED_GRADE) revert InvalidMember();

        address oldPrimus = primus;
        primus = newPrimus;
        ++leadershipVersion;
        ++memberVersion[oldPrimus];
        ++memberVersion[newPrimus];
        emit PrimusChanged(oldPrimus, newPrimus);
    }

    /// @notice Propose a clan action (Admission G3..G6, Kick, GradeChange G3..G6, Replace Primus).
    function proposeAction(ActionType aType, address target, uint8 grade)
        external
        onlyMember
        returns (uint256 actionId)
    {
        return _proposeAction(aType, target, grade);
    }

    function _proposeAction(ActionType aType, address target, uint8 grade) internal returns (uint256 actionId) {
        uint256 threshold;
        address excluded;
        if (aType == ActionType.AddMember) {
            if (target == address(0) || target == address(this) || isMember[target]) revert InvalidMember();
            if (grade < 1 || grade > GRADE_COUNT) revert InvalidParam();
            threshold = getAdmissionThreshold(grade);
        } else if (aType == ActionType.KickMember) {
            if (!isMember[target] || target == primus || msg.sender == target) revert InvalidMember();
            threshold = getKickThreshold(memberGrades[target]);
            excluded = target;
        } else if (aType == ActionType.ChangeGrade) {
            if (!isMember[target] || target == primus) revert InvalidMember();
            if (grade < 1 || grade > GRADE_COUNT || memberGrades[target] == grade) revert InvalidParam();
            if (grade < memberGrades[target]) {
                if (msg.sender == target) revert IneligibleVoter();
                threshold = getKickThreshold(memberGrades[target]);
                excluded = target;
            } else {
                threshold = getAdmissionThreshold(grade);
            }
        } else if (aType == ActionType.ReplacePrimus) {
            if (target == address(0) || target == address(this) || target == primus) revert InvalidMember();
            require(isMember[target] && memberGrades[target] == PRIMUS_REQUIRED_GRADE, "New primus must be Grade 6");
            if (msg.sender == primus) revert IneligibleVoter();
            threshold = 7_500;
            excluded = primus;
        }
        if (threshold == 0) require(msg.sender == primus, "Only primus");

        actionId = ++actionCount;
        GovernanceAction storage action = actions[actionId];
        action.actionType = aType;
        action.target = target;
        action.grade = grade;
        actionRules[actionId] = ActionRules(
            votingClock,
            uint16(threshold),
            excluded,
            leadershipVersion,
            totalWeight - memberWeights[excluded],
            memberVersion[target]
        );

        hasVotedAction[actionId][msg.sender] = true;
        uint256 voterWeight = memberWeights[msg.sender];
        action.forVotes = voterWeight;

        emit ActionProposed(actionId, aType, target, grade, msg.sender);
        emit ActionVoted(actionId, msg.sender, voterWeight);

        if (_isActionThresholdMet(actionId)) {
            _executeAction(actionId);
        }
    }

    /// @notice Support an active action. Zero-delay execution triggers instantly when threshold is met.
    function supportAction(uint256 actionId) external onlyMember {
        GovernanceAction storage action = actions[actionId];
        _validateAction(actionId);
        if (hasVotedAction[actionId][msg.sender]) revert IneligibleVoter();

        ActionRules storage rules = actionRules[actionId];
        if (msg.sender == rules.excluded) revert IneligibleVoter();
        uint208 data = votingHistory[msg.sender].upperLookup(rules.snapshot);
        if (data >> 8 != membershipIncarnation[msg.sender] || uint8(data) == 0) revert IneligibleVoter();

        hasVotedAction[actionId][msg.sender] = true;
        uint256 voterWeight = uint8(data);
        action.forVotes += voterWeight;

        emit ActionVoted(actionId, msg.sender, voterWeight);

        if (_isActionThresholdMet(actionId)) {
            _executeAction(actionId);
        }
    }

    /// @notice Check if threshold is met for an action.
    function isActionThresholdMet(uint256 actionId) external view returns (bool) {
        return _isActionThresholdMet(actionId);
    }

    function _isActionThresholdMet(uint256 actionId) internal view returns (bool) {
        _validateAction(actionId);
        ActionRules storage rules = actionRules[actionId];
        return _meetsThreshold(actions[actionId].forVotes, rules.eligibleWeight, rules.threshold);
    }

    function _meetsThreshold(uint256 votes, uint256 eligible, uint256 threshold) private pure returns (bool) {
        if (eligible == 0) return false;
        if (threshold == 5_001) return votes * 10_000 > 5_000 * eligible;
        if (threshold == 50_001) return votes * 100_000 >= 50_001 * eligible;
        return votes * 10_000 >= threshold * eligible;
    }

    function _recordVotingWeight(address member) private {
        ++votingClock;
        // Incarnations use 200 bits; the six fixed grades have weight <= 32 (or zero on exit).
        votingHistory[member].push(
            votingClock, (uint208(membershipIncarnation[member]) << 8) | uint8(memberWeights[member])
        );
    }

    function _validateAction(uint256 actionId) private view {
        GovernanceAction storage action = actions[actionId];
        if (action.target == address(0) || action.executed) revert StaleAction();
        if (action.actionType == ActionType.SetLimits || action.actionType == ActionType.Spend) return;
        ActionRules storage rules = actionRules[actionId];
        if (rules.targetVersion != memberVersion[action.target]) revert StaleAction();
        if (action.actionType == ActionType.AddMember) {
            if (isMember[action.target]) revert StaleAction();
        } else if (!isMember[action.target]) {
            revert StaleAction();
        } else if (action.actionType == ActionType.ReplacePrimus) {
            if (rules.leadership != leadershipVersion) revert StaleAction();
        } else if (action.target == primus) {
            revert StaleAction();
        }
    }

    function _executeAction(uint256 actionId) internal {
        _validateAction(actionId);
        GovernanceAction storage action = actions[actionId];
        action.executed = true;

        if (action.actionType == ActionType.AddMember) {
            invitations[action.target] = action.grade;
            ++memberVersion[action.target];
            emit InvitationSent(action.target, action.grade);
        } else if (action.actionType == ActionType.KickMember) {
            _removeMember(action.target);
        } else if (action.actionType == ActionType.ChangeGrade) {
            _changeGrade(action.target, action.grade);
        } else if (action.actionType == ActionType.ReplacePrimus) {
            _setPrimus(action.target);
        } else if (action.actionType == ActionType.SetLimits) {
            (uint256 p, uint256 m) = abi.decode(actionPayloads[actionId], (uint256, uint256));
            if (p == 0 || m < p) revert InvalidParam();
            pettyLimit = p;
            majorLimit = m;
            emit SpendingLimitsChanged(p, m);
        } else if (action.actionType == ActionType.Spend) {
            (address recipient, uint256 amount, bytes32 referenceId, bytes32 categoryId) =
                abi.decode(actionPayloads[actionId], (address, uint256, bytes32, bytes32));
            if (amount > operatingBalance()) revert BadState();
            revenueDistributor.claimAccountFor(address(this));
            paymentToken.forceApprove(address(revenueDistributor), amount);
            revenueDistributor.pay(categoryId, referenceId, amount, 0, recipient);
            emit OperatingSpent(recipient, referenceId, amount);
        }

        emit ActionExecuted(actionId, action.actionType, action.target);
    }

    /// @notice Operating treasury balance available for operational expenditure.
    function operatingBalance() public view returns (uint256) {
        uint256 total = paymentToken.balanceOf(address(this)) + revenueDistributor.accountRevenue(address(this));
        if (total <= lockedCollectionFunds) return 0;
        return total - lockedCollectionFunds;
    }

    /// @notice Deposit operating funds into Syndicate treasury.
    function depositOperating(uint256 amount, bytes32 referenceId, bytes32 categoryId) external nonReentrant {
        if (amount == 0) revert InvalidParam();
        revenueDistributor.payFor(
            PaymentSettlement.Payment(referenceId, categoryId, 0, 0, address(this), address(0), amount, 0, 0),
            msg.sender
        );
        emit OperatingDeposit(msg.sender, referenceId, amount);
    }

    /// @notice Member claims accrued owner earnings from a Syndicate-held asset into the operating balance.
    function claimDeviceRevenue(address assetToken) external onlyMember nonReentrant returns (uint256 amount) {
        uint256 beforeBalance = paymentToken.balanceOf(address(this));
        revenueDistributor.claim(assetToken);
        amount = paymentToken.balanceOf(address(this)) - beforeBalance;
        if (amount == 0) revert BadState();
        emit DeviceRevenueReceived(assetToken, amount);
    }

    /// @notice Propose updating both spending limits together (>= 65% points vote).
    function proposeLimits(uint256 newPetty, uint256 newMajor) external onlyMember returns (uint256 actionId) {
        if (newPetty == 0 || newMajor < newPetty) revert InvalidParam();
        return _createPayloadAction(ActionType.SetLimits, 6_500, abi.encode(newPetty, newMajor));
    }

    /// @notice Propose an operating expense (>= 50.001% up to pettyLimit, >= 65% up to majorLimit).
    function proposeSpend(address recipient, uint256 amount, bytes32 referenceId, bytes32 categoryId)
        external
        onlyMember
        nonReentrant
        returns (uint256 actionId)
    {
        if (recipient == address(0) || recipient == address(this) || amount == 0 || amount > majorLimit) {
            revert InvalidParam();
        }
        if (amount > operatingBalance()) revert BadState();
        uint16 threshold = amount <= pettyLimit ? 50_001 : 6_500;
        return _createPayloadAction(ActionType.Spend, threshold, abi.encode(recipient, amount, referenceId, categoryId));
    }

    function _createPayloadAction(ActionType aType, uint16 threshold, bytes memory payload)
        internal
        returns (uint256 actionId)
    {
        actionId = ++actionCount;
        GovernanceAction storage action = actions[actionId];
        action.actionType = aType;
        action.target = address(this);
        actionPayloads[actionId] = payload;
        actionRules[actionId] = ActionRules(votingClock, threshold, address(0), leadershipVersion, totalWeight, 0);
        hasVotedAction[actionId][msg.sender] = true;
        uint256 voterWeight = memberWeights[msg.sender];
        action.forVotes = voterWeight;
        emit ActionProposed(actionId, aType, address(this), 0, msg.sender);
        emit ActionVoted(actionId, msg.sender, voterWeight);
        if (_isActionThresholdMet(actionId)) _executeAction(actionId);
    }

    function setTribunal(address newTribunal) external onlyAdmin {
        address old = tribunal;
        tribunal = newTribunal;
        emit TribunalSet(old, newTribunal);
    }

    function setAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert InvalidParam();
        address old = admin;
        admin = newAdmin;
        emit AdminSet(old, newAdmin);
    }

    /// @notice Judicial seizure of EURO payment tokens by the Tribunal.
    function judicialSeizePayment(address to, uint256 amount, bytes32 categoryId) external onlyTribunal nonReentrant {
        _seizePayment(to, amount, categoryId);
    }

    /// @notice Judicial seizure of any token (including APU tokens) held by the Syndicate by the Tribunal.
    function judicialSeizeToken(address token, address to, uint256 amount, bytes32 categoryId)
        external
        onlyTribunal
        nonReentrant
    {
        if (token == address(0) || to == address(0) || to == address(this) || amount == 0) {
            revert InvalidParam();
        }

        if (token == address(paymentToken)) {
            _seizePayment(to, amount, categoryId);
        } else {
            IERC20(token).safeTransfer(to, amount);
            emit JudicialTokenSeized(token, to, amount);
        }
    }

    function _seizePayment(address to, uint256 amount, bytes32 categoryId) internal {
        if (to == address(0) || to == address(this) || amount == 0) revert InvalidParam();
        revenueDistributor.claimAccountFor(address(this));
        uint256 totalBal = paymentToken.balanceOf(address(this));
        if (amount > totalBal) revert BadState();

        uint256 opBal = operatingBalance();
        if (amount > opBal) {
            lockedCollectionFunds = totalBal - amount;
        }

        paymentToken.forceApprove(address(revenueDistributor), amount);
        uint256 net =
            revenueDistributor.pay(categoryId, keccak256(abi.encode(address(this), ++settlementNonce)), amount, 0, to);
        if (net != amount) revert ChargesDeferred();
        emit JudicialPaymentSeized(to, amount);
    }

    /// @notice Primus starts a proportional dues collection round. Quotas are snapshotted across all current members.
    function startCollection(uint256 targetAmount, bytes32 purpose, bytes32 categoryId, bytes32 refundCategoryId)
        external
        onlyPrimus
        returns (uint256 collectionId)
    {
        require(activeCollectionId == 0, "Active collection in progress");
        if (targetAmount == 0 || members.length == 0 || totalWeight == 0 || targetAmount < members.length) {
            revert InvalidParam();
        }

        collectionId = ++collectionCount;
        activeCollectionId = collectionId;

        Collection storage col = collections[collectionId];
        col.id = collectionId;
        col.targetAmount = targetAmount;
        col.memberCount = members.length;
        col.status = CollectionStatus.Active;
        col.purpose = purpose;

        uint256 allocated = 0;
        for (uint256 i = 0; i < members.length; i++) {
            address m = members[i];
            uint256 q;
            if (i == members.length - 1) {
                q = targetAmount - allocated;
            } else {
                q = Math.mulDiv(targetAmount, memberWeights[m], totalWeight);
                allocated += q;
            }
            if (q == 0) revert InvalidParam();
            collectionQuotas[collectionId][m] = q;
        }

        revenueDistributor.paymentRegistry().currentRule(categoryId);
        revenueDistributor.paymentRegistry().currentRule(refundCategoryId);
        collectionCategory[collectionId] = categoryId;
        collectionRefundCategory[collectionId] = refundCategoryId;
        collectionRevision[collectionId] = revenueDistributor.paymentRegistry().currentRevision(categoryId);
        collectionOpenedAt[collectionId] = block.timestamp;
        emit CollectionStarted(collectionId, targetAmount, purpose, members.length);
    }

    /// @notice Member pays their exact proportional dues quota.
    function payQuota(uint256 collectionId) external nonReentrant {
        Collection storage col = collections[collectionId];
        if (col.status != CollectionStatus.Active) revert BadState();

        uint256 quota = collectionQuotas[collectionId][msg.sender];
        if (quota == 0) revert InvalidMember();
        require(!hasPaidQuota[collectionId][msg.sender], "Quota already paid");

        hasPaidQuota[collectionId][msg.sender] = true;
        col.paidCount += 1;
        col.collectedAmount += quota;
        lockedCollectionFunds += quota;

        uint256 net = revenueDistributor.payFor(
            PaymentSettlement.Payment(
                keccak256(abi.encode(address(this), collectionId, msg.sender)),
                collectionCategory[collectionId],
                collectionRevision[collectionId],
                0,
                address(this),
                address(0),
                quota,
                collectionOpenedAt[collectionId],
                collectionOpenedAt[collectionId] + 7 days
            ),
            msg.sender
        );
        if (net != quota) revert ChargesDeferred();
        emit QuotaPaid(collectionId, msg.sender, quota);

        if (col.paidCount == col.memberCount) {
            col.status = CollectionStatus.Completed;
            activeCollectionId = 0;
            lockedCollectionFunds -= col.collectedAmount;
            emit CollectionCompleted(collectionId, col.collectedAmount);
        }
    }

    /// @notice Primus cancels an incomplete collection round, enabling refunds for members who already paid.
    function cancelCollection(uint256 collectionId) external onlyPrimus nonReentrant {
        Collection storage col = collections[collectionId];
        if (col.status != CollectionStatus.Active) revert BadState();

        col.status = CollectionStatus.Cancelled;
        activeCollectionId = 0;

        emit CollectionCancelled(collectionId, col.collectedAmount);
    }

    /// @notice Member claims back their paid dues from a cancelled collection.
    function claimRefund(uint256 collectionId) external nonReentrant {
        Collection storage col = collections[collectionId];
        if (col.status != CollectionStatus.Cancelled) revert BadState();
        require(hasPaidQuota[collectionId][msg.sender], "No payment to refund");
        require(!hasRefunded[collectionId][msg.sender], "Already refunded");

        hasRefunded[collectionId][msg.sender] = true;
        uint256 amount = collectionQuotas[collectionId][msg.sender];
        if (amount == 0) revert InvalidParam();

        lockedCollectionFunds -= amount;
        revenueDistributor.claimAccountFor(address(this));
        paymentToken.forceApprove(address(revenueDistributor), amount);
        uint256 net = revenueDistributor.pay(
            collectionRefundCategory[collectionId],
            keccak256(abi.encode(address(this), collectionId, msg.sender, "refund")),
            amount,
            0,
            msg.sender
        );
        if (net != amount) revert ChargesDeferred();

        emit RefundClaimed(collectionId, msg.sender, amount);
    }

    function getCollection(uint256 collectionId) external view returns (Collection memory) {
        return collections[collectionId];
    }

    function getMemberQuota(uint256 collectionId, address member)
        external
        view
        returns (uint256 quota, bool paid, bool refunded)
    {
        return (
            collectionQuotas[collectionId][member],
            hasPaidQuota[collectionId][member],
            hasRefunded[collectionId][member]
        );
    }

    function getUnpaidMembers(uint256 collectionId) external view returns (address[] memory) {
        Collection storage col = collections[collectionId];
        if (col.status == CollectionStatus.None) return new address[](0);

        uint256 unpaidCount = col.memberCount - col.paidCount;
        address[] memory unpaid = new address[](unpaidCount);
        uint256 idx = 0;
        for (uint256 i = 0; i < members.length; i++) {
            address m = members[i];
            if (collectionQuotas[collectionId][m] > 0 && !hasPaidQuota[collectionId][m]) {
                unpaid[idx++] = m;
            }
        }
        return unpaid;
    }
}
