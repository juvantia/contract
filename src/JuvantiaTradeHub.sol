// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PaymentSettlement} from "./PaymentSettlement.sol";
import {JuvantiaRevenueDistributor} from "./JuvantiaRevenueDistributor.sol";
import {JuvantiaPaymentRegistry} from "./JuvantiaPaymentRegistry.sol";

contract JuvantiaTradeHub is Initializable, OwnableUpgradeable, UUPSUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public currencyToken;
    JuvantiaRevenueDistributor public revenueDistributor;

    struct Order {
        address seller;
        address assetToken;
        uint256 amountRemaining;
        uint256 pricePerToken; // Price in currencyToken per 10**18 units of assetToken
        bool isActive;
    }

    mapping(uint256 => Order) public orders;
    uint256 public nextOrderId;

    // Reserved legacy UUPS storage slot. New proceeds are held only by the distributor.
    mapping(address => uint256) private _deprecatedPendingWithdrawals;

    // Appended state; the legacy UUPS slots and Order struct are preserved.
    mapping(uint256 => uint256) public orderRevision;
    mapping(uint256 => uint256) public orderOpenedAt;
    mapping(uint256 => uint256) public orderExpiresAt;
    uint256 private fillNonce;
    mapping(uint256 => bytes32) public orderCategory;
    mapping(uint256 => uint256) public orderMinFill;
    mapping(uint256 => bool) public orderAllOrNothing;

    event OrderCreated(
        uint256 indexed orderId,
        address indexed seller,
        address indexed assetToken,
        uint256 amount,
        uint256 pricePerToken
    );
    event OrderRulesSet(uint256 indexed orderId, uint256 minFill, bool allOrNothing);
    event OrderFilled(uint256 indexed orderId, address indexed buyer, uint256 amount, uint256 totalCost);
    event OrderCancelled(uint256 indexed orderId);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _currencyToken, address initialOwner, address distributor) public initializer {
        __Ownable_init(initialOwner);

        require(_currencyToken != address(0), "Invalid currency token");
        currencyToken = IERC20(_currencyToken);
        require(address(JuvantiaRevenueDistributor(distributor).revenueToken()) == _currencyToken, "Token mismatch");
        revenueDistributor = JuvantiaRevenueDistributor(distributor);
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    /**
     * @dev Create an order to sell `amount` of `assetToken`.
     * @param assetToken The address of the asset being sold.
     * @param amount The total number of asset tokens (e.g., 1000 * 10**18).
     * @param pricePerToken The price in currencyToken for ONE full asset token (i.e. 10**18 wei).
     */
    function createOrder(address assetToken, uint256 amount, uint256 pricePerToken, bytes32 categoryId)
        external
        nonReentrant
        returns (uint256)
    {
        return _createOrder(assetToken, amount, pricePerToken, categoryId, 0, false);
    }

    /**
     * @dev Create an order with on-chain execution constraints (`minFill` or `allOrNothing`).
     * @param minFill Minimum share base units per partial fill (0 disables; must be 0 if `allOrNothing`).
     * @param allOrNothing When true, buyers must fill the entire remaining order in one transaction.
     */
    function createOrder(
        address assetToken,
        uint256 amount,
        uint256 pricePerToken,
        bytes32 categoryId,
        uint256 minFill,
        bool allOrNothing
    ) external nonReentrant returns (uint256) {
        return _createOrder(assetToken, amount, pricePerToken, categoryId, minFill, allOrNothing);
    }

    function _createOrder(
        address assetToken,
        uint256 amount,
        uint256 pricePerToken,
        bytes32 categoryId,
        uint256 minFill,
        bool allOrNothing
    ) internal returns (uint256) {
        require(amount > 0, "Amount must be > 0");
        require(pricePerToken > 0, "Price must be > 0");
        require(assetToken != address(0), "Invalid asset token");
        if (allOrNothing) {
            require(minFill == 0, "Min fill unused for all-or-nothing");
        } else if (minFill > 0) {
            require(minFill <= amount, "Min fill exceeds amount");
        }
        require(revenueDistributor.registeredAssets(assetToken), "Unknown asset");
        JuvantiaPaymentRegistry.Rule memory rule = revenueDistributor.paymentRegistry().currentRule(categoryId);
        require(rule.destinations & 4 != 0 && rule.sourceRoles & 1 != 0, "Category does not permit trade");

        // Transfer asset tokens from seller to JuvantiaTradeHub (requires prior approval)
        IERC20(assetToken).safeTransferFrom(msg.sender, address(this), amount);
        revenueDistributor.escrowDeposit(assetToken, msg.sender, amount);

        uint256 orderId = nextOrderId++;
        orders[orderId] = Order({
            seller: msg.sender,
            assetToken: assetToken,
            amountRemaining: amount,
            pricePerToken: pricePerToken,
            isActive: true
        });

        orderCategory[orderId] = categoryId;
        orderRevision[orderId] = revenueDistributor.paymentRegistry().currentRevision(categoryId);
        orderOpenedAt[orderId] = block.timestamp;
        orderExpiresAt[orderId] = 0; // Orders never expire; tax revision stays locked from listing.
        if (minFill > 0) {
            orderMinFill[orderId] = minFill;
        }
        if (allOrNothing) {
            orderAllOrNothing[orderId] = true;
        }
        emit OrderCreated(orderId, msg.sender, assetToken, amount, pricePerToken);
        if (minFill > 0 || allOrNothing) {
            emit OrderRulesSet(orderId, minFill, allOrNothing);
        }
        return orderId;
    }

    /**
     * @dev Buy a specific `amount` from an order.
     */
    function fillOrder(uint256 orderId, uint256 amount) external nonReentrant {
        Order storage order = orders[orderId];
        require(order.isActive, "Order inactive");
        require(amount > 0 && amount <= order.amountRemaining, "Invalid amount");
        if (orderAllOrNothing[orderId]) {
            require(amount == order.amountRemaining, "All-or-nothing order");
        } else {
            uint256 minFill = orderMinFill[orderId];
            if (minFill > 0) {
                require(amount >= minFill || amount == order.amountRemaining, "Below min fill");
            }
        }

        // Euro-token base units per full share. Round up so splitting fills cannot underpay.
        uint256 totalCost = Math.mulDiv(amount, order.pricePerToken, 1e18, Math.Rounding.Ceil);
        require(totalCost > 0, "Total cost too small");

        order.amountRemaining -= amount;
        if (order.amountRemaining == 0) {
            order.isActive = false;
        }

        revenueDistributor.payFor(
            PaymentSettlement.Payment(
                keccak256(abi.encode(address(this), orderId, ++fillNonce)),
                orderCategory[orderId],
                orderRevision[orderId],
                2,
                order.seller,
                order.assetToken,
                totalCost,
                orderOpenedAt[orderId],
                orderExpiresAt[orderId]
            ),
            msg.sender
        );

        // Transfer asset tokens to buyer
        revenueDistributor.escrowWithdraw(order.assetToken, order.seller, amount);
        IERC20(order.assetToken).safeTransfer(msg.sender, amount);

        emit OrderFilled(orderId, msg.sender, amount, totalCost);
    }

    /**
     * @dev Seller cancels their active order and reclaims unsold tokens.
     */
    function cancelOrder(uint256 orderId) external nonReentrant {
        Order storage order = orders[orderId];
        require(order.isActive, "Order inactive");
        require(order.seller == msg.sender, "Not the seller");

        uint256 amountToReturn = order.amountRemaining;
        order.amountRemaining = 0;
        order.isActive = false;

        // Return remaining asset tokens to the seller
        revenueDistributor.escrowWithdraw(order.assetToken, order.seller, amountToReturn);
        IERC20(order.assetToken).safeTransfer(msg.sender, amountToReturn);

        emit OrderCancelled(orderId);
    }

    /// @notice Compatibility view; payouts use RevenueDistributor.claim/claimBatch exclusively.
    function pendingWithdrawals(address account) external view returns (uint256) {
        return revenueDistributor.pendingTradeProceeds(account);
    }
}
