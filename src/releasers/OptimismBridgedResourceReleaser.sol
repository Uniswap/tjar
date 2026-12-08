// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.29;

import {Currency} from "v4-core/types/Currency.sol";
import {IL2StandardBridge} from "../interfaces/external/IL2StandardBridge.sol";
import {IOptimismMintableERC20} from "../interfaces/external/IOptimismMintableERC20.sol";
import {ExchangeReleaser} from "./ExchangeReleaser.sol";

/// @title OptimismBridgedResourceReleaser
/// @notice A releaser for OP-stack L2s that delivers the collected resource to a recipient on
/// L1 via the standard bridge — for revenue tokens whose meaningful destination lives on L1
/// (a mainnet operations wallet, a treasury, or 0xdead for canonical burns that a local L2
/// transfer could not achieve)
/// @dev **Stage 1: L2 collection and bridge initiation**
/// - a redeemer calls `release()`, paying the resource to this contract (`resourceRecipient`
///   is pinned to `address(this)`)
/// - the TokenJar releases accumulated fee assets to the redeemer's recipient
/// - `_afterRelease()` initiates a bridge withdrawal of this contract's full resource balance
///   to `l1ResourceRecipient`
/// **Stage 2: L1 finalization**
/// - the L2StandardBridge burns the L2 representation held by this contract
/// - a cross-domain message is queued (7-day challenge period on mainnet)
/// - the L1StandardBridge finalizes the withdrawal and delivers the underlying token to
///   `l1ResourceRecipient` on L1
/// @dev The resource must be withdrawable through the L2 Standard Bridge (an
/// OptimismMintableERC20, e.g. bridged USDC.e — NOT native CCTP USDC). If it ever stops being
/// withdrawable (e.g. a bridged→native token migration), every release reverts and fees safely
/// accumulate in the jar; the remedy is a jar rotation to a fresh releaser, not a config change.
/// @dev Config surface relative to the base: `resource` is frozen after construction and
/// `resourceRecipient` is pinned to `address(this)` (both enforced via _validateConfig — the
/// two-stage flow breaks under either changing); `threshold` and `maxReleaseLength` remain
/// mutable through the usual atomic setConfig; `l1ResourceRecipient` and `withdrawalMinGas` are
/// mutable via their own setters. A partner wanting a different bridged resource deploys a fresh
/// releaser and rotates the jar to it.
/// @custom:security-contact security@uniswap.org
contract OptimismBridgedResourceReleaser is ExchangeReleaser {
  /// @notice Thrown when a config update attempts to change the frozen resource
  error ResourceFrozen();

  /// @notice Thrown when a config update attempts to move resourceRecipient off this contract
  error RecipientNotSelf();

  /// @notice Thrown when setting the L1 resource recipient to the zero address
  error InvalidL1ResourceRecipient();

  /// @notice Thrown when the withdrawal min gas is outside [MIN_WITHDRAWAL_GAS, MAX_WITHDRAWAL_GAS]
  error InvalidWithdrawalMinGas();

  /// @notice Emitted when the L1 resource recipient is set, including at construction
  /// @param oldL1ResourceRecipient The previous L1 recipient (address(0) at construction)
  /// @param newL1ResourceRecipient The new L1 recipient
  event L1ResourceRecipientSet(
    address indexed oldL1ResourceRecipient, address indexed newL1ResourceRecipient
  );

  /// @notice Emitted when the withdrawal min gas is set, including at construction
  /// @param oldWithdrawalMinGas The previous min gas (0 at construction)
  /// @param newWithdrawalMinGas The new min gas
  event WithdrawalMinGasSet(uint32 oldWithdrawalMinGas, uint32 newWithdrawalMinGas);

  /// @dev OP-stack predeploy address of the L2 Standard Bridge — identical on every OP-stack
  /// chain. Vendored as a constant (with IL2StandardBridge) so the heavyweight optimism
  /// dependency is not needed.
  address internal constant L2_STANDARD_BRIDGE = 0x4200000000000000000000000000000000000010;

  /// @notice The lowest allowed `withdrawalMinGas`
  uint32 public constant MIN_WITHDRAWAL_GAS = 200_000;

  /// @notice The highest allowed `withdrawalMinGas`
  /// @dev Above ~15.9M the L1 finalization cannot fit in the 2^24 per-transaction gas cap
  /// (EIP-7825) and the withdrawal can never be finalized
  uint32 public constant MAX_WITHDRAWAL_GAS = 10_000_000;

  /// @notice Where the bridged resource is delivered on L1
  /// @dev `0xdead` is fine for burn-style configs
  address public l1ResourceRecipient;

  /// @notice The minimum gas the L1 messenger gives to the L1StandardBridge call that delivers
  /// the resource to `l1ResourceRecipient`
  uint32 public withdrawalMinGas;

  /// @notice Creates a new OptimismBridgedResourceReleaser instance
  /// @param _resource The address of the resource token (must be an OptimismMintableERC20
  /// withdrawable through the L2 Standard Bridge)
  /// @param _threshold The initial amount of resource tokens required per release
  /// @param _tokenJar The address of the TokenJar contract holding accumulated fee assets
  /// @param _feeController The address of the singleton protocol fee controller
  /// @param _l1ResourceRecipient The L1 address the bridged resource is delivered to
  /// @param _withdrawalMinGas The initial min gas of the L1 bridge call
  /// @dev Sets resourceRecipient to address(this) to enable the two-stage flow:
  ///      Stage 1: collect tokens here (L2) -> Stage 2: bridge to the L1 recipient
  constructor(
    address _resource,
    uint256 _threshold,
    address _tokenJar,
    address _feeController,
    address _l1ResourceRecipient,
    uint32 _withdrawalMinGas
  ) ExchangeReleaser(_resource, _threshold, _tokenJar, address(this), _feeController) {
    require(_l1ResourceRecipient != address(0), InvalidL1ResourceRecipient());
    // rehearse the bridge's withdrawTo dispatch: the resource is frozen, so a non-bridgeable
    // token here would brick every release with no config fix — fail at deploy instead
    try IOptimismMintableERC20(_resource).l1Token() returns (address l1Token) {
      require(l1Token != address(0), InvalidConfig());
    } catch {
      revert InvalidConfig();
    }
    l1ResourceRecipient = _l1ResourceRecipient;
    emit L1ResourceRecipientSet(address(0), _l1ResourceRecipient);
    _setWithdrawalMinGas(_withdrawalMinGas);
  }

  /// @notice Set the L1 address the bridged resource is delivered to
  /// @dev only callable by the `configSetter` or the `owner`; reverts on the zero address
  /// (`0xdead` is fine for burn-style configs). Deliberately does NOT bump the release nonce:
  /// the L1 destination does not change the terms a searcher prices against — the same
  /// rationale as setConfigSetter. Withdrawals already initiated are unaffected; the bridge
  /// delivers them to the recipient captured at initiation.
  /// @param _l1ResourceRecipient The new L1 recipient
  function setL1ResourceRecipient(address _l1ResourceRecipient) external onlyConfigSetterOrOwner {
    require(_l1ResourceRecipient != address(0), InvalidL1ResourceRecipient());
    emit L1ResourceRecipientSet(l1ResourceRecipient, _l1ResourceRecipient);
    l1ResourceRecipient = _l1ResourceRecipient;
  }

  /// @notice Set the min gas of the L1 bridge call for withdrawals initiated from now on
  /// @dev only callable by the `configSetter` or the `owner`; reverts outside
  /// [MIN_WITHDRAWAL_GAS, MAX_WITHDRAWAL_GAS]. Does NOT bump the release nonce: like the L1
  /// recipient, it does not change the terms a searcher prices against. Raise it when the L1
  /// bridge call needs more gas, e.g. after an L1 gas repricing.
  /// @param _withdrawalMinGas The new min gas
  function setWithdrawalMinGas(uint32 _withdrawalMinGas) external onlyConfigSetterOrOwner {
    _setWithdrawalMinGas(_withdrawalMinGas);
  }

  function _setWithdrawalMinGas(uint32 _withdrawalMinGas) private {
    require(
      _withdrawalMinGas >= MIN_WITHDRAWAL_GAS && _withdrawalMinGas <= MAX_WITHDRAWAL_GAS,
      InvalidWithdrawalMinGas()
    );
    emit WithdrawalMinGasSet(withdrawalMinGas, _withdrawalMinGas);
    withdrawalMinGas = _withdrawalMinGas;
  }

  /// @notice Constrains the release configuration to the two-stage-flow invariants
  /// @dev Runs on every config write, including the constructor's initial set (when `resource`
  /// is still unset and may be chosen freely)
  function _validateConfig(address _resource, address _resourceRecipient, uint256, uint256)
    internal
    view
    override
  {
    require(address(resource) == address(0) || _resource == address(resource), ResourceFrozen());
    require(_resourceRecipient == address(this), RecipientNotSelf());
  }

  /// @notice Hook called after assets are released — initiates stage 2 withdrawal to L1
  /// @dev Bridges this contract's FULL resource balance rather than `threshold`: the amount
  /// actually received is what gets delivered (immune to same-transaction threshold reads
  /// racing a config change, and sweeps any dust or donations along with the release payment)
  function _afterRelease(Currency[] calldata, address) internal override {
    // Stage 2: initiate the bridge withdrawal to the L1 recipient. The bridge will:
    // 1. burn the L2 representation held by this contract
    // 2. queue a cross-domain message for L1
    // 3. after the challenge period, deliver the underlying resource to the L1 recipient
    IL2StandardBridge(L2_STANDARD_BRIDGE)
      .withdrawTo(
        address(resource),
        l1ResourceRecipient,
        resource.balanceOf(address(this)),
        withdrawalMinGas,
        bytes("")
      );
  }
}
