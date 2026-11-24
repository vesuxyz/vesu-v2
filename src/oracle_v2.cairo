use starknet::{ClassHash, ContractAddress};
use vesu::data_model::AssetPrice;
use vesu::oracle::OracleConfig;

/// Upper bound on any decimals value the router exponentiates. Every `pow_10` argument on the price
/// path comes from a source-reported `decimals`, and `10^n` overflows `u256` for `n >= 78` — a panic
/// inside `price()`, which the non-reverting guarantee does not permit. Cached decimals are bounded
/// at configuration time; the decimals a Pragma response carries are bounded at read time.
pub const MAX_DECIMALS: u8 = 30;

/// Longest hold a guard config may set. A day is far past any human response time, so a longer hold
/// could only ever be a configuration mistake.
pub const MAX_JUMP_HOLD: u64 = 86400;

/// Most past rounds the jump check reads per feed, which bounds the gas of a guarded action. The walk
/// stops at the first round at or before the start of the hold, so a feed reads only as many rounds
/// as it published within the hold: a heartbeat-paced feed reads one or two. 48 covers a 600 s hold
/// down to a 12.5 s cadence — the STRK/USD feed published every ~17 s during the September 4 window.
/// A feed faster than `jump_hold / 48` is compared over its last 48 rounds rather than the full hold.
pub const MAX_JUMP_LOOKBACK: u32 = 48;

/// [SCALE] largest `anchor_headroom` a Scaled route may set (1%). The headroom is meant to absorb one
/// discrete yield credit of a wrapper, which is a few basis points (Endur's largest measured credit is
/// 0.42 bps). A Scaled asset is typically paired with its own underlying at a high LTV, so a headroom
/// of several percent would admit an overvaluation comparable to the pair's liquidation margin; the
/// bound catches that configuration mistake.
pub const MAX_ANCHOR_HEADROOM: u128 = 10_000_000_000_000_000;

/// How long after its ETA a proposed route change can still be applied. Past it the proposal expires
/// and has to be proposed again: the timelock is a notice period, and a proposal left pending for
/// months would otherwise be applicable at any moment without a fresh one.
pub const ROUTE_CHANGE_GRACE: u64 = 7 * 86400;

/// Bounds on the route timelock, which is fixed at deployment. Below a day the notice period is too
/// short for a pool's users and curator to react to a proposal. Above 30 days it gives no further
/// protection, and an absurd value would overflow `propose` and `apply` and leave every route frozen.
pub const MIN_ROUTE_TIMELOCK: u64 = 86400;
pub const MAX_ROUTE_TIMELOCK: u64 = 30 * 86400;

#[derive(PartialEq, Copy, Drop, Serde, Default, starknet::Store)]
pub enum PriceRouteKind {
    /// unconfigured
    #[default]
    None,
    /// direct feed; composed with `quote_asset` if the feed is not USD denominated
    Chainlink,
    /// base leg × on-chain ERC-4626 conversion rate
    Scaled,
    /// legacy path, retained for assets without an acceptable route; spot only, no TWAP.
    /// The Ekubo TWAP kind is deferred from v1 (Oracle_Redesign.md §5). If it returns it must be appended
    /// after this variant: one inserted before it would change how every stored `Pragma` route decodes.
    Pragma,
}

#[derive(PartialEq, Copy, Drop, Serde, starknet::Store)]
pub struct ChainlinkConfig {
    /// aggregator proxy
    pub feed: ContractAddress,
    /// derived at configuration time from `decimals()`; any value passed in is ignored
    pub feed_decimals: u8,
    /// [seconds] 0 = disabled
    pub max_staleness: u64,
    /// 0 = the feed is USD quoted and this route is terminal; otherwise the asset the feed is
    /// denominated in, which must itself be routed to a terminal kind
    pub quote_asset: ContractAddress,
}

#[derive(PartialEq, Copy, Drop, Serde, starknet::Store)]
pub struct ScaledConfig {
    /// the underlying asset, supplying the quote leg; must be routed to a terminal kind
    pub base_asset: ContractAddress,
    /// ERC-4626 shaped share token
    pub wrapper: ContractAddress,
    /// derived at configuration time; any value passed in is ignored
    pub share_decimals: u8,
    /// derived at configuration time; the divisor that normalises the rate to SCALE
    pub underlying_decimals: u8,
    /// [SCALE] anchor rate, derived at configuration time
    pub ref_rate: u128,
    /// [seconds] when the anchor was taken, derived at configuration time
    pub ref_timestamp: u64,
    /// [SCALE / second] slope of the upper bound
    pub max_growth_per_second: u128,
    /// [SCALE] lower bound as a fraction of `ref_rate`
    pub min_rate_ratio: u128,
    /// [SCALE] absolute ceiling
    pub max_rate: u128,
    /// [SCALE] headroom the ceiling keeps above the anchor from the moment it is taken. A wrapper's rate
    /// does not grow continuously: yield is credited in discrete steps (a rewards claim, a NAV report),
    /// and a step landing shortly after an anchor would otherwise sit above a ceiling that has had no
    /// time to grow, invalidating the asset until the slope catches up. Sized to cover the largest
    /// expected single credit; <= MAX_ANCHOR_HEADROOM
    pub anchor_headroom: u128,
}

/// Per-asset thresholds of the price guard (Oracle_Redesign.md §6.7). The guard never touches
/// `price()`: it only tells a pool that has opted in to hold liquidations and risk-raising actions
/// while a price looks wrong. A zero threshold switches that check off.
#[derive(PartialEq, Copy, Drop, Serde, Default, starknet::Store)]
pub struct GuardConfig {
    /// [SCALE] largest tolerated deviation of the Pragma reference from the routed price. It governs
    /// the asset's own price and, where the asset is the quote or base leg of a composite route, that
    /// composite too: the composite is held while this asset's price fails this check.
    pub max_deviation: u128,
    /// [SCALE] largest tolerated move of this asset's Chainlink feed within `jump_hold`. It governs the
    /// asset's own feed and, where the asset is the quote or base leg of a composite route, that leg
    /// too; a `Scaled` asset's own value is unused, as its price moves with its base leg.
    pub max_jump: u128,
    /// [seconds] how long a move larger than `max_jump` holds; zero exactly when `max_jump` is
    pub jump_hold: u64,
}

/// What the guard concluded about one asset, and the measurements behind it, so that a monitor can
/// read the same numbers the pool acts on.
#[derive(PartialEq, Copy, Drop, Serde)]
pub struct PriceCheck {
    /// false: hold liquidations and risk-raising actions on pairs listing this asset
    pub confirmed: bool,
    /// [SCALE] deviation of the asset's own reference from its routed price; 0 when not measured. For
    /// a composite route `confirmed` can be false while this is within the asset's bound: its quote
    /// or base leg failed the leg's own deviation check, whose numbers `price_check(leg)` reports
    pub deviation: u256,
    /// whether a deviation was measured: the check is on and both prices are valid
    pub has_reference: bool,
    /// [SCALE] largest move found across the checked Chainlink legs within their holds
    pub jump: u256,
    /// whether at least one Chainlink leg was checked and every checked leg had a readable history.
    /// Also false while a checked leg is held at the start of a new feed phase: `confirmed` is then
    /// false because the move across the phase change cannot be measured, not because one was found
    pub has_history: bool,
}

/// The read a pool makes before a liquidation or a risk-raising action once its curator has enabled
/// the guard. Kept apart from `IOracleV2` so that a pool depends on this one entrypoint only.
#[starknet::interface]
pub trait IPriceGuard<TContractState> {
    fn price_check(self: @TContractState, asset: ContractAddress) -> PriceCheck;
}

#[starknet::interface]
pub trait IOracleV2<TContractState> {
    fn route_kind(self: @TContractState, asset: ContractAddress) -> PriceRouteKind;
    fn chainlink_config(self: @TContractState, asset: ContractAddress) -> ChainlinkConfig;
    fn scaled_config(self: @TContractState, asset: ContractAddress) -> ScaledConfig;
    fn pragma_config(self: @TContractState, asset: ContractAddress) -> OracleConfig;
    fn pragma_oracle(self: @TContractState) -> ContractAddress;
    fn route_timelock(self: @TContractState) -> u64;
    /// `(is_pending, kind, eta)` — `kind` is only meaningful while `is_pending` is true, since
    /// `None` is itself a proposable kind
    fn pending_route_change(self: @TContractState, asset: ContractAddress) -> (bool, PriceRouteKind, u64);
    /// number of live composite routes whose quote or base leg `asset` is. While it is non-zero,
    /// `apply_route_change` refuses to deactivate `asset` or to make its route composite
    fn dependents(self: @TContractState, asset: ContractAddress) -> u32;

    /// price of `asset` resolved without composition; the quote leg of every composite route
    fn price_terminal(self: @TContractState, asset: ContractAddress) -> AssetPrice;
    /// [SCALE] conversion rate of a `Scaled` route and whether it is within its bounds
    fn conversion_rate(self: @TContractState, asset: ContractAddress) -> (u256, bool);
    /// Pragma config read by `reference_price`, `reference_deviation` and the guard's deviation
    /// check, never by `price()`
    fn reference_pragma_config(self: @TContractState, asset: ContractAddress) -> OracleConfig;
    /// independent Pragma price of `asset`; never used to price a position
    fn reference_price(self: @TContractState, asset: ContractAddress) -> AssetPrice;
    /// [SCALE] deviation of the reference price from the routed price; never changes `price()`
    fn reference_deviation(self: @TContractState, asset: ContractAddress) -> (u256, bool);
    fn guard_config(self: @TContractState, asset: ContractAddress) -> GuardConfig;

    /// manager only and immediate: lists an asset that has never been listed. A deactivated asset
    /// cannot be listed again; it is reactivated with a timelocked `propose_*` route change
    fn add_chainlink_asset(ref self: TContractState, asset: ContractAddress, config: ChainlinkConfig);
    fn add_scaled_asset(ref self: TContractState, asset: ContractAddress, config: ScaledConfig);
    fn add_pragma_asset(ref self: TContractState, asset: ContractAddress, config: OracleConfig);

    fn propose_chainlink_route(ref self: TContractState, asset: ContractAddress, config: ChainlinkConfig);
    fn propose_scaled_route(ref self: TContractState, asset: ContractAddress, config: ScaledConfig);
    fn propose_pragma_route(ref self: TContractState, asset: ContractAddress, config: OracleConfig);
    /// deactivates `asset`: its price becomes `{ value: 0, is_valid: false }` once applied, while
    /// its typed config stays in place. Reactivating it is a timelocked `propose_*` route change
    fn propose_none_route(ref self: TContractState, asset: ContractAddress);
    /// applies the pending change once its ETA has passed and before `ROUTE_CHANGE_GRACE` after it;
    /// a composite route's quote or base leg is checked again at this point. A change that would
    /// leave `asset` without a terminal route (a deactivation, a `Scaled` route, a Chainlink route
    /// with a `quote_asset`) is refused with `asset-has-dependents` while a live composite route
    /// stands on `asset`: re-route or deactivate those first, see `dependents`
    fn apply_route_change(ref self: TContractState, asset: ContractAddress);
    fn cancel_route_change(ref self: TContractState, asset: ContractAddress);

    /// manager only: re-anchors to the rate the wrapper currently reports, both to tighten a stale
    /// cone and to re-accept a rate that has left it after a loss event
    fn reanchor(ref self: TContractState, asset: ContractAddress);

    /// manager only and immediate, as it never reaches `price()`: sets the reference config of
    /// `asset`, or clears it when `pragma_key` is zero (which also switches the guard's deviation
    /// check off for `asset`). A set reference needs a non-zero `timeout` and `number_of_sources`,
    /// so that it can go stale or dark and pass the guard rather than hold it
    fn set_reference_pragma_config(ref self: TContractState, asset: ContractAddress, config: OracleConfig);
    /// manager only and immediate, as it never reaches `price()`: sets the guard thresholds of `asset`
    fn set_guard_config(ref self: TContractState, asset: ContractAddress, config: GuardConfig);

    fn manager(self: @TContractState) -> ContractAddress;
    fn pending_manager(self: @TContractState) -> ContractAddress;
    fn nominate_manager(ref self: TContractState, pending_manager: ContractAddress);
    fn accept_manager_ownership(ref self: TContractState);

    fn upgrade_name(self: @TContractState) -> felt252;
    fn upgrade(
        ref self: TContractState,
        new_implementation: ClassHash,
        eic_implementation_data: Option<(ClassHash, Span<felt252>)>,
    );
}

#[starknet::contract]
pub mod OracleV2 {
    use core::integer::u512_safe_div_rem_by_u256;
    use core::num::traits::{WideMul, Zero};
    use openzeppelin::access::ownable::OwnableComponent;
    use openzeppelin::access::ownable::OwnableComponent::InternalImpl;
    use openzeppelin::utils::math::{Rounding, u256_mul_div};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::syscalls::{call_contract_syscall, replace_class_syscall};
    use starknet::{
        ClassHash, ContractAddress, SyscallResultTrait, get_block_timestamp, get_caller_address, get_contract_address,
    };
    use vesu::data_model::AssetPrice;
    use vesu::math::pow_10;
    use vesu::oracle::{IOracle, OracleConfig, assert_oracle_config};
    use vesu::oracle_v2::{
        ChainlinkConfig, GuardConfig, IOracleV2, IOracleV2Dispatcher, IOracleV2DispatcherTrait, IPriceGuard,
        MAX_ANCHOR_HEADROOM, MAX_DECIMALS, MAX_JUMP_HOLD, MAX_JUMP_LOOKBACK, MAX_ROUTE_TIMELOCK, MIN_ROUTE_TIMELOCK,
        PriceCheck, PriceRouteKind, ROUTE_CHANGE_GRACE, ScaledConfig,
    };
    use vesu::pool::{IEICDispatcherTrait, IEICLibraryDispatcher};
    use vesu::units::SCALE;
    use vesu::vendor::chainlink::{IChainlinkAggregatorDispatcher, IChainlinkAggregatorDispatcherTrait, Round};
    use vesu::vendor::erc20::{IERC20MetadataDispatcher, IERC20MetadataDispatcherTrait};
    use vesu::vendor::erc4626::{IERC4626Dispatcher, IERC4626DispatcherTrait};
    use vesu::vendor::pragma::{DataType, PragmaPricesResponse};

    #[storage]
    struct Storage {
        // asset -> route kind; the dispatcher for every price read. `None` is both "never configured"
        // and "deactivated"; `listed` tells them apart.
        routes: Map<ContractAddress, PriceRouteKind>,
        // asset -> whether it has ever had a route. `add_*` lists only never-listed assets; a
        // deactivated asset comes back through `propose_*` / `apply` like any other route change, so
        // its new route is public for the whole timelock. Without it, `apply` of a `None` route and an
        // `add_*` in one multicall would swap a live asset's route with no notice of the new config.
        listed: Map<ContractAddress, bool>,
        // asset -> number of live composite routes whose quote or base leg it is (a Chainlink route
        // with this `quote_asset`, a Scaled route with this `base_asset`). A composite prices invalid
        // unless its leg is terminal, so while the count is non-zero `apply_route_change` refuses to
        // deactivate the asset or to make its route composite. Kept exact by every path that sets a
        // live route (`add_*`, `apply_route_change`); a deactivated dependent is not counted, as only
        // the live route kind decides, not the typed config it leaves behind.
        dependents: Map<ContractAddress, u32>,
        chainlink_configs: Map<ContractAddress, ChainlinkConfig>,
        scaled_configs: Map<ContractAddress, ScaledConfig>,
        pragma_configs: Map<ContractAddress, OracleConfig>,
        // asset -> Pragma config read by `reference_price`, `reference_deviation` and the guard's
        // deviation check, so an independent source is watched against the routed one without ever
        // pricing a position
        reference_pragma_configs: Map<ContractAddress, OracleConfig>,
        // asset -> price guard thresholds (§6.7); read only by `price_check`, never by `price()`
        guard_configs: Map<ContractAddress, GuardConfig>,
        // pending (timelocked) route changes; asset -> (kind, eta). `pending_active` is the gate,
        // not `pending_kinds`, because `None` is itself a proposable kind (a delisting).
        pending_active: Map<ContractAddress, bool>,
        pending_kinds: Map<ContractAddress, PriceRouteKind>,
        pending_etas: Map<ContractAddress, u64>,
        pending_chainlink_configs: Map<ContractAddress, ChainlinkConfig>,
        pending_scaled_configs: Map<ContractAddress, ScaledConfig>,
        pending_pragma_configs: Map<ContractAddress, OracleConfig>,
        // delay applied to any change of an already configured route
        route_timelock: u64,
        // the address of the pragma oracle contract
        pragma_oracle: ContractAddress,
        // the address of the manager of the oracle
        manager: ContractAddress,
        // the address of the pending (nominated) manager
        pending_manager: ContractAddress,
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetRoute {
        #[key]
        pub asset: ContractAddress,
        pub kind: PriceRouteKind,
    }

    /// Emitted whenever a typed config is written, staged (`pending: true`) or live
    /// (`pending: false`), so the full parameters of a change are visible for the whole timelock
    /// rather than only at the moment it lands.
    #[derive(Drop, starknet::Event)]
    pub struct SetChainlinkConfig {
        #[key]
        pub asset: ContractAddress,
        pub pending: bool,
        pub config: ChainlinkConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetScaledConfig {
        #[key]
        pub asset: ContractAddress,
        pub pending: bool,
        pub config: ScaledConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetPragmaConfig {
        #[key]
        pub asset: ContractAddress,
        pub pending: bool,
        pub config: OracleConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetReferencePragmaConfig {
        #[key]
        pub asset: ContractAddress,
        pub config: OracleConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetGuardConfig {
        #[key]
        pub asset: ContractAddress,
        pub config: GuardConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ProposeRouteChange {
        #[key]
        pub asset: ContractAddress,
        pub kind: PriceRouteKind,
        pub eta: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CancelRouteChange {
        #[key]
        pub asset: ContractAddress,
        pub kind: PriceRouteKind,
        pub eta: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetAnchor {
        #[key]
        pub asset: ContractAddress,
        pub previous_ref_rate: u128,
        pub ref_rate: u128,
        pub ref_timestamp: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SetManager {
        #[key]
        pub manager: ContractAddress,
        pub previous_manager: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct NominateManager {
        #[key]
        pub pending_manager: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ContractUpgraded {
        #[key]
        pub new_implementation: ClassHash,
        pub eic_implementation: Option<ClassHash>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        SetRoute: SetRoute,
        SetChainlinkConfig: SetChainlinkConfig,
        SetScaledConfig: SetScaledConfig,
        SetPragmaConfig: SetPragmaConfig,
        SetReferencePragmaConfig: SetReferencePragmaConfig,
        SetGuardConfig: SetGuardConfig,
        ProposeRouteChange: ProposeRouteChange,
        CancelRouteChange: CancelRouteChange,
        SetAnchor: SetAnchor,
        ContractUpgraded: ContractUpgraded,
        SetManager: SetManager,
        NominateManager: NominateManager,
    }

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);

    #[abi(embed_v0)]
    impl OwnableTwoStepImpl = OwnableComponent::OwnableTwoStepImpl<ContractState>;

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        manager: ContractAddress,
        pragma_oracle: ContractAddress,
        route_timelock: u64,
    ) {
        self.ownable.initializer(owner);
        assert!(manager.is_non_zero(), "invalid-zero-manager");
        self.manager.write(manager);
        self.pending_manager.write(Zero::zero());

        assert!(pragma_oracle.is_non_zero(), "invalid-zero-pragma-oracle");
        self.pragma_oracle.write(pragma_oracle);
        assert!(route_timelock >= MIN_ROUTE_TIMELOCK && route_timelock <= MAX_ROUTE_TIMELOCK, "invalid-route-timelock");
        self.route_timelock.write(route_timelock);
    }

    fn invalid() -> AssetPrice {
        AssetPrice { value: 0, is_valid: false }
    }

    fn zero_chainlink_config() -> ChainlinkConfig {
        ChainlinkConfig { feed: Zero::zero(), feed_decimals: 0, max_staleness: 0, quote_asset: Zero::zero() }
    }

    fn zero_scaled_config() -> ScaledConfig {
        ScaledConfig {
            base_asset: Zero::zero(),
            wrapper: Zero::zero(),
            share_decimals: 0,
            underlying_decimals: 0,
            ref_rate: 0,
            ref_timestamp: 0,
            max_growth_per_second: 0,
            min_rate_ratio: 0,
            max_rate: 0,
            anchor_headroom: 0,
        }
    }

    fn zero_pragma_config() -> OracleConfig {
        OracleConfig {
            pragma_key: 0,
            timeout: 0,
            number_of_sources: 0,
            start_time_offset: 0,
            time_window: 0,
            aggregation_mode: Default::default(),
        }
    }

    /// Performs a contract call that must not revert the caller. A panicking, missing or
    /// non-deserializable callee yields `None` instead of propagating the failure.
    fn safe_call(target: ContractAddress, selector: felt252, calldata: Span<felt252>) -> Option<Span<felt252>> {
        match call_contract_syscall(target, selector, calldata) {
            Result::Ok(response) => Option::Some(response),
            Result::Err(_) => Option::None,
        }
    }

    /// `x * y / denominator` rounded down, or `None` when the quotient does not fit a u256 (or the
    /// denominator is zero). `u256_mul_div` panics in that case, and on the price path both factors
    /// come from a source: a feed or a wrapper answering an absurd value must degrade the price to
    /// invalid, not revert every pool interaction that reads it.
    fn checked_mul_div(x: u256, y: u256, denominator: u256) -> Option<u256> {
        let denominator: NonZero<u256> = denominator.try_into()?;
        let (quotient, _) = u512_safe_div_rem_by_u256(x.wide_mul(y), denominator);
        quotient.try_into()
    }

    #[generate_trait]
    impl InternalFunctions of InternalFunctionsTrait {
        /// Reads the Chainlink feed and scales the answer to SCALE.
        /// # Returns
        /// * `ratio` - [SCALE] the feed answer, denominated in the feed's quote asset
        /// * `is_valid` - false if the read failed, the answer is zero, the round never completed
        ///   or the answer is stale
        fn chainlink_ratio(self: @ContractState, config: ChainlinkConfig) -> (u256, bool) {
            let response = match safe_call(config.feed, selector!("latest_round_data"), array![].span()) {
                Option::Some(response) => response,
                Option::None => { return (0, false); },
            };
            let mut span = response;
            let round = match Serde::<Round>::deserialize(ref span) {
                Option::Some(round) => round,
                Option::None => { return (0, false); },
            };
            if round.answer == 0 || round.updated_at == 0 {
                return (0, false);
            }

            let ratio = u256_mul_div(round.answer.into(), SCALE, pow_10(config.feed_decimals.into()), Rounding::Floor);

            let block_timestamp = get_block_timestamp();
            let time_delta = if round.updated_at >= block_timestamp {
                0
            } else {
                block_timestamp - round.updated_at
            };
            let fresh = config.max_staleness == 0 || time_delta <= config.max_staleness;

            (ratio, fresh && ratio != 0)
        }

        /// Reads `convert_to_assets(10^share_decimals)` from the wrapper and normalises it to SCALE.
        /// The divisor is `10^underlying_decimals` because the returned amount is denominated in
        /// underlying units, not in share units.
        fn conversion_rate_of(self: @ContractState, config: ScaledConfig) -> (u256, bool) {
            let mut calldata = array![];
            let shares: u256 = pow_10(config.share_decimals.into());
            Serde::serialize(@shares, ref calldata);

            let response = match safe_call(config.wrapper, selector!("convert_to_assets"), calldata.span()) {
                Option::Some(response) => response,
                Option::None => { return (0, false); },
            };
            let mut span = response;
            let assets = match Serde::<u256>::deserialize(ref span) {
                Option::Some(assets) => assets,
                Option::None => { return (0, false); },
            };

            // the wrapper's answer is unbounded: a rate that does not fit cannot be in the cone either
            let rate = match checked_mul_div(assets, SCALE, pow_10(config.underlying_decimals.into())) {
                Option::Some(rate) => rate,
                Option::None => { return (0, false); },
            };
            (rate, self.rate_in_bounds(config, rate))
        }

        /// Bounds the conversion rate against the stored anchor. Evaluated arithmetically so that
        /// `price` remains a view: the anchor is only ever written by `reanchor`.
        /// The ceiling starts `anchor_headroom` above the anchor and grows by `max_growth_per_second`
        /// from there, so that a discrete yield credit right after the anchor stays inside the cone.
        fn rate_in_bounds(self: @ContractState, config: ScaledConfig, rate: u256) -> bool {
            if rate == 0 {
                return false;
            }
            let block_timestamp = get_block_timestamp();
            let elapsed: u256 = if block_timestamp > config.ref_timestamp {
                (block_timestamp - config.ref_timestamp).into()
            } else {
                0
            };

            let mut upper = config.ref_rate.into()
                + config.anchor_headroom.into()
                + config.max_growth_per_second.into() * elapsed;
            let max_rate: u256 = config.max_rate.into();
            if upper > max_rate {
                upper = max_rate;
            }
            let lower = u256_mul_div(config.ref_rate.into(), config.min_rate_ratio.into(), SCALE, Rounding::Floor);

            rate >= lower && rate <= upper
        }

        /// Legacy Pragma path: the aggregated spot answer, with isolated reads.
        ///
        /// There is no TWAP branch. `oracle.cairo` optionally routes through the summary-stats
        /// contract's `calculate_twap`, and that is deliberately not reproduced here: it is a second
        /// external contract and a second set of failure modes on the read path, for a smoothing
        /// window no listed asset uses (Oracle_Redesign.md §10, step 1).
        /// `start_time_offset` and `time_window` are therefore rejected at configuration time rather
        /// than ignored, so a TWAP-shaped config cannot silently resolve to spot.
        ///
        /// Takes the config rather than the asset because it serves two maps: the route's own
        /// `pragma_configs` and the monitoring-only `reference_pragma_configs`.
        fn price_pragma(self: @ContractState, config: OracleConfig) -> AssetPrice {
            let OracleConfig { pragma_key, timeout, number_of_sources, aggregation_mode, .. } = config;
            if pragma_key.is_zero() {
                return invalid();
            }

            let mut calldata = array![];
            Serde::serialize(@DataType::SpotEntry(pragma_key), ref calldata);
            Serde::serialize(@aggregation_mode, ref calldata);
            let data_response = match safe_call(self.pragma_oracle.read(), selector!("get_data"), calldata.span()) {
                Option::Some(response) => response,
                Option::None => { return invalid(); },
            };
            let mut data_span = data_response;
            let response = match Serde::<PragmaPricesResponse>::deserialize(ref data_span) {
                Option::Some(response) => response,
                Option::None => { return invalid(); },
            };

            // `decimals` is supplied by the source at read time and feeds `pow_10` directly, so it
            // has to be bounded here: an out of range value would overflow and revert the read path
            // rather than degrade to an invalid price.
            if response.decimals > MAX_DECIMALS.into() {
                return invalid();
            }
            let price = u256_mul_div(response.price.into(), SCALE, pow_10(response.decimals.into()), Rounding::Floor);

            let block_timestamp = get_block_timestamp();
            let time_delta = if response.last_updated_timestamp >= block_timestamp {
                0
            } else {
                block_timestamp - response.last_updated_timestamp
            };
            // the normalised value, not the raw answer: a raw 1 at 30 decimals floors to 0, and a zero
            // price must never be valid (a debt priced at zero borrows against nothing)
            let is_valid = (timeout == 0 || time_delta <= timeout)
                && (number_of_sources <= response.num_sources_aggregated)
                && price != 0;

            AssetPrice { value: price, is_valid }
        }

        /// Multiplies a ratio by the price of the asset it is denominated in. The quote leg is
        /// resolved terminally, which caps composition at exactly one level.
        fn compose(
            self: @ContractState, ratio: u256, ratio_is_valid: bool, quote_asset: ContractAddress,
        ) -> AssetPrice {
            let quote = self.resolve(quote_asset, true);
            // both factors are source values; a product that does not fit has nothing to surface
            let value = match checked_mul_div(ratio, quote.value, SCALE) {
                Option::Some(value) => value,
                Option::None => { return invalid(); },
            };
            AssetPrice { value, is_valid: ratio_is_valid && quote.is_valid && value != 0 }
        }

        /// Resolves the price of `asset`. With `terminal_only` every composite kind returns invalid,
        /// which is what makes a cycle structurally impossible: the quote leg of a composite route
        /// can never itself compose.
        fn resolve(self: @ContractState, asset: ContractAddress, terminal_only: bool) -> AssetPrice {
            match self.routes.read(asset) {
                PriceRouteKind::None => invalid(),
                PriceRouteKind::Pragma => self.price_pragma(self.pragma_configs.read(asset)),
                PriceRouteKind::Chainlink => {
                    let config = self.chainlink_configs.read(asset);
                    let (ratio, ratio_is_valid) = self.chainlink_ratio(config);
                    if config.quote_asset.is_zero() {
                        AssetPrice { value: ratio, is_valid: ratio_is_valid && ratio != 0 }
                    } else if terminal_only {
                        invalid()
                    } else {
                        self.compose(ratio, ratio_is_valid, config.quote_asset)
                    }
                },
                PriceRouteKind::Scaled => {
                    if terminal_only {
                        return invalid();
                    }
                    let config = self.scaled_configs.read(asset);
                    let (rate, rate_is_valid) = self.conversion_rate_of(config);
                    self.compose(rate, rate_is_valid, config.base_asset)
                },
            }
        }

        /// Deviation between the reference and the price the pools read: their absolute difference
        /// relative to the smaller of the two. Dividing by the smaller price makes the result depend
        /// only on the ratio of the two prices, not on which source reads higher: the check asks
        /// whether two sources disagree, without deciding which of them is right.
        /// `(0, false)` unless both prices are valid, so a dead or stale reference measures nothing.
        ///
        /// The measurement is not capped at 100%: a reference at half the routed price reads 100%,
        /// and so does one at double. `max_deviation` itself stays capped at 100% by
        /// `set_guard_config`. A gap too large for the quotient to fit a u256 is still a measured
        /// one: it is reported as the largest value, which is past any bound, rather than reverting.
        fn deviation_of(self: @ContractState, asset: ContractAddress) -> (u256, bool) {
            let routed = self.resolve(asset, false);
            let reference = self.price_pragma(self.reference_pragma_configs.read(asset));
            if !routed.is_valid || !reference.is_valid || routed.value == 0 || reference.value == 0 {
                return (0, false);
            }
            let (delta, smaller) = if reference.value > routed.value {
                (reference.value - routed.value, routed.value)
            } else {
                (routed.value - reference.value, reference.value)
            };
            match checked_mul_div(delta, SCALE, smaller) {
                Option::Some(deviation) => (deviation, true),
                Option::None => (core::num::traits::Bounded::<u256>::MAX, true),
            }
        }

        /// Reads a Chainlink round through `safe_call`; `None` for a failed, malformed or empty one.
        fn read_round(self: @ContractState, feed: ContractAddress, round_id: Option<felt252>) -> Option<Round> {
            let response = match round_id {
                Option::Some(id) => safe_call(feed, selector!("round_data"), array![id].span()),
                Option::None => safe_call(feed, selector!("latest_round_data"), array![].span()),
            };
            let mut span = response?;
            let round = Serde::<Round>::deserialize(ref span)?;
            if round.answer == 0 || round.updated_at == 0 {
                return Option::None;
            }
            Option::Some(round)
        }

        /// Largest relative move between the latest answer of `feed` and every round of the last
        /// `jump_hold` seconds, the first round at or before the start of that window included — so a
        /// move holds for `jump_hold` from when it happened, however often the feed updates after it.
        /// Comparing with the previous round only would release the hold at the very next update of a
        /// price that is still wrong. At most `MAX_JUMP_LOOKBACK` past rounds are read.
        ///
        /// A feed's round ids are `phase * 2^128 + aggregator round`: the phase advances when the feed
        /// switches aggregator, and each aggregator numbers its rounds from 1. The walk cannot leave a
        /// phase, because the feed does not expose where the previous one ended. If it arrives at the
        /// first round of a phase later than the first while still inside the window, the answers that
        /// stood before the switch are out of reach and a move across it would go unseen, so that is
        /// reported and the caller holds instead of passing. The hold is bounded: it ends `jump_hold`
        /// after that first round was published, since from then on the walk stops at a round at or
        /// before the window start (or the latest round itself is that old). An aggregator that was
        /// already publishing for longer than `jump_hold` when the feed switched to it causes no hold.
        /// # Returns
        /// * `jump` - [SCALE] the largest move, relative to the earlier answer
        /// * `has_history` - false if the latest round, or the round before it while inside the window,
        ///   could not be read; the check then has nothing to compare and passes
        /// * `at_phase_start` - the walk stopped at the first round of a phase later than the first
        ///   before covering the hold window
        fn feed_jump(self: @ContractState, feed: ContractAddress, jump_hold: u64) -> (u256, bool, bool) {
            let latest = match self.read_round(feed, Option::None) {
                Option::Some(round) => round,
                Option::None => { return (0, false, false); },
            };
            let block_timestamp = get_block_timestamp();
            let window_start = if block_timestamp > jump_hold {
                block_timestamp - jump_hold
            } else {
                0
            };
            // the latest answer has stood for the whole hold: nothing within it can have moved
            if latest.updated_at <= window_start {
                return (0, true, false);
            }

            let latest_answer: u256 = latest.answer.into();
            let mut jump: u256 = 0;
            let mut has_history = false;
            let mut at_phase_start = false;
            let mut round_id = latest.round_id;
            let mut lookback: u32 = 0;
            while lookback != MAX_JUMP_LOOKBACK {
                // phase in the high 128 bits, aggregator round (from 1) in the low ones
                let id: u256 = round_id.into();
                if id.low <= 1 {
                    // nothing earlier in this phase. Past phase 1 an earlier aggregator's answers exist
                    // but cannot be read, and every round walked so far is inside the window
                    at_phase_start = id.high > 1;
                    break;
                }
                round_id = round_id - 1;
                let round = match self.read_round(feed, Option::Some(round_id)) {
                    Option::Some(round) => round,
                    Option::None => { break; },
                };
                has_history = true;
                let earlier: u256 = round.answer.into();
                let delta = if latest_answer > earlier {
                    latest_answer - earlier
                } else {
                    earlier - latest_answer
                };
                let move = u256_mul_div(delta, SCALE, earlier, Rounding::Floor);
                if move > jump {
                    jump = move;
                }
                if round.updated_at <= window_start {
                    break;
                }
                lookback += 1;
            }
            (jump, has_history, at_phase_start)
        }

        /// The jump check for one leg: the Chainlink feed of `leg`'s own route under `leg`'s guard
        /// config. Only USD quoted (terminal) and composite Chainlink routes have a feed to check.
        /// # Returns
        /// * `passes` - false if the leg moved more than its `max_jump` within its `jump_hold`, or if
        ///   its feed started a new phase within `jump_hold` and the walk reached that phase's first
        ///   round: the move across the phase change cannot be measured, so the leg holds until
        ///   `jump_hold` after that round
        /// * `jump` - [SCALE] the largest move found
        /// * `has_history` - whether the leg's history was readable; false for a leg held at a phase
        ///   start, whatever the rounds of the new phase show
        /// * `checked` - false if the leg has no Chainlink route or its jump check is off
        fn leg_jump(self: @ContractState, leg: ContractAddress) -> (bool, u256, bool, bool) {
            let config = self.guard_configs.read(leg);
            if config.max_jump == 0 || self.routes.read(leg) != PriceRouteKind::Chainlink {
                return (true, 0, false, false);
            }
            let (jump, has_history, at_phase_start) = self
                .feed_jump(self.chainlink_configs.read(leg).feed, config.jump_hold);
            (!at_phase_start && jump <= config.max_jump.into(), jump, has_history && !at_phase_start, true)
        }

        fn assert_manager(self: @ContractState) {
            assert!(get_caller_address() == self.manager.read(), "caller-not-manager");
        }

        /// A quote leg must resolve without composing: a USD denominated Chainlink feed, or Pragma.
        fn assert_terminal_route(self: @ContractState, quote_asset: ContractAddress) {
            match self.routes.read(quote_asset) {
                PriceRouteKind::Pragma => {},
                PriceRouteKind::Chainlink => {
                    assert!(self.chainlink_configs.read(quote_asset).quote_asset.is_zero(), "quote-asset-not-terminal");
                },
                _ => { assert!(false, "quote-asset-not-terminal"); },
            }
        }

        /// Fills in the derived fields of a Chainlink config and validates the rest.
        fn validated_chainlink_config(
            self: @ContractState, asset: ContractAddress, config: ChainlinkConfig,
        ) -> ChainlinkConfig {
            assert!(config.feed.is_non_zero(), "invalid-zero-feed");
            if config.quote_asset.is_non_zero() {
                assert!(config.quote_asset != asset, "self-referential-quote-asset");
                self.assert_terminal_route(config.quote_asset);
            }
            let feed_decimals = IChainlinkAggregatorDispatcher { contract_address: config.feed }.decimals();
            assert!(feed_decimals <= MAX_DECIMALS, "feed-decimals-out-of-range");
            ChainlinkConfig { feed_decimals, ..config }
        }

        /// Fills in the derived fields of a Scaled config (decimals and anchor) and validates the rest.
        fn validated_scaled_config(self: @ContractState, asset: ContractAddress, config: ScaledConfig) -> ScaledConfig {
            assert!(config.wrapper.is_non_zero(), "invalid-zero-wrapper");
            // The rate is read from `wrapper` but the route is keyed on `asset`; letting them differ
            // is a degree of freedom with no use, and a config error that silently prices one token
            // off another token's rate.
            assert!(config.wrapper == asset, "wrapper-must-be-the-asset");
            assert!(config.base_asset.is_non_zero(), "invalid-zero-base-asset");
            assert!(config.base_asset != asset, "self-referential-base-asset");
            self.assert_terminal_route(config.base_asset);

            let wrapper = IERC4626Dispatcher { contract_address: config.wrapper };
            assert!(wrapper.asset() == config.base_asset, "wrapper-underlying-mismatch");
            let share_decimals = wrapper.decimals();
            let underlying_decimals = IERC20MetadataDispatcher { contract_address: config.base_asset }.decimals();
            assert!(share_decimals <= MAX_DECIMALS, "share-decimals-out-of-range");
            assert!(underlying_decimals <= MAX_DECIMALS, "underlying-decimals-out-of-range");

            assert!(
                config.min_rate_ratio != 0 && config.min_rate_ratio <= SCALE.try_into().unwrap(),
                "invalid-min-rate-ratio",
            );
            // Zero is the struct's natural unset value and would pin the ceiling at `ref_rate`, so
            // the first wei of yield accrual would invalidate the route permanently.
            assert!(config.max_growth_per_second != 0, "invalid-zero-max-growth");
            assert!(config.anchor_headroom <= MAX_ANCHOR_HEADROOM, "invalid-anchor-headroom");

            let shares: u256 = pow_10(share_decimals.into());
            let assets = wrapper.convert_to_assets(shares);
            let rate = u256_mul_div(assets, SCALE, pow_10(underlying_decimals.into()), Rounding::Floor);
            assert!(rate >= SCALE, "anchor-rate-below-parity");
            let ref_rate: u128 = rate.try_into().expect('anchor-rate-overflow');
            assert!(config.max_rate >= ref_rate, "max-rate-below-anchor");

            ScaledConfig {
                share_decimals, underlying_decimals, ref_rate, ref_timestamp: get_block_timestamp(), ..config,
            }
        }

        fn set_route(ref self: ContractState, asset: ContractAddress, kind: PriceRouteKind) {
            self.listed.write(asset, true);
            self.routes.write(asset, kind);
            self.emit(SetRoute { asset, kind });
        }

        /// The asset the live route of `asset` composes over: the `quote_asset` of a Chainlink route
        /// (zero when the feed is USD denominated), the `base_asset` of a Scaled route, zero for
        /// `Pragma` and `None`. It goes by the live route kind, because a typed config outlives its
        /// route: a deactivated asset, or one moved to another kind, keeps the old config in storage.
        fn route_leg(self: @ContractState, asset: ContractAddress) -> ContractAddress {
            match self.routes.read(asset) {
                PriceRouteKind::Chainlink => self.chainlink_configs.read(asset).quote_asset,
                PriceRouteKind::Scaled => self.scaled_configs.read(asset).base_asset,
                _ => Zero::zero(),
            }
        }

        /// Moves one dependent from `old_leg` to `new_leg` in the `dependents` count, where zero
        /// stands for "no leg". Called with the leg an asset's live route had before a write and the
        /// one it has after, so the count of an asset always equals the number of live composite
        /// routes standing on it. The decrement cannot underflow while that holds: `old_leg` was
        /// counted when the route that named it went live.
        fn move_dependent(ref self: ContractState, old_leg: ContractAddress, new_leg: ContractAddress) {
            if old_leg == new_leg {
                return;
            }
            if old_leg.is_non_zero() {
                self.dependents.write(old_leg, self.dependents.read(old_leg) - 1);
            }
            if new_leg.is_non_zero() {
                self.dependents.write(new_leg, self.dependents.read(new_leg) + 1);
            }
        }

        /// A composite route needs its leg to be terminal (`assert_terminal_route`), and `resolve`
        /// prices it invalid otherwise. An asset that live composites stand on must therefore keep a
        /// terminal route, or their pairs freeze, repayments included, with their own configs
        /// unchanged.
        fn assert_no_dependents(self: @ContractState, asset: ContractAddress) {
            assert!(self.dependents.read(asset) == 0, "asset-has-dependents");
        }

        /// `assert_oracle_config` plus the rejection of the summary-stats TWAP parameters, which this
        /// router does not implement. Ignoring them would give an operator a config that reads as a
        /// TWAP and resolves to spot.
        fn validated_pragma_config(self: @ContractState, config: OracleConfig) -> OracleConfig {
            assert_oracle_config(config);
            assert!(config.start_time_offset == 0 && config.time_window == 0, "pragma-twap-not-supported");
            config
        }

        fn assert_unrouted(self: @ContractState, asset: ContractAddress) {
            assert!(asset.is_non_zero(), "invalid-zero-asset");
            assert!(self.routes.read(asset) == PriceRouteKind::None, "route-already-set");
            assert!(!self.listed.read(asset), "asset-previously-listed");
        }

        /// Registers a pending route change. Any change to a listed asset, live or deactivated, passes
        /// through the timelock; only the first listing of an asset does not.
        fn propose(ref self: ContractState, asset: ContractAddress, kind: PriceRouteKind) {
            assert!(self.listed.read(asset), "route-not-set");
            let eta = get_block_timestamp() + self.route_timelock.read();
            self.pending_active.write(asset, true);
            self.pending_kinds.write(asset, kind);
            self.pending_etas.write(asset, eta);
            self.emit(ProposeRouteChange { asset, kind, eta });
        }

        /// Discards a staged change. `pending_active` alone would be enough to make the staged
        /// config unreachable; it is zeroed too so that a reader of raw storage cannot mistake a
        /// stale entry for a live proposal.
        fn clear_pending(ref self: ContractState, asset: ContractAddress, kind: PriceRouteKind) {
            self.pending_active.write(asset, false);
            self.pending_kinds.write(asset, PriceRouteKind::None);
            self.pending_etas.write(asset, 0);
            match kind {
                PriceRouteKind::None => {},
                PriceRouteKind::Chainlink => self.pending_chainlink_configs.write(asset, zero_chainlink_config()),
                PriceRouteKind::Scaled => self.pending_scaled_configs.write(asset, zero_scaled_config()),
                PriceRouteKind::Pragma => self.pending_pragma_configs.write(asset, zero_pragma_config()),
            }
        }

        /// Re-anchors a `Scaled` route to the rate the wrapper currently reports and emits the
        /// change. Rejects an anchor its own ceiling would already exclude: that would leave
        /// `upper = max_rate < ref_rate`, invalidating the asset on every subsequent read.
        fn write_anchor(ref self: ContractState, asset: ContractAddress, config: ScaledConfig) -> ScaledConfig {
            let previous_ref_rate = self.scaled_configs.read(asset).ref_rate;
            let ref_rate = self.observed_rate(config);
            assert!(config.max_rate >= ref_rate, "max-rate-below-anchor");
            let ref_timestamp = get_block_timestamp();
            let anchored = ScaledConfig { ref_rate, ref_timestamp, ..config };
            self.scaled_configs.write(asset, anchored);
            self.emit(SetAnchor { asset, previous_ref_rate, ref_rate, ref_timestamp });
            anchored
        }

        /// Reads the current rate of a `Scaled` route directly from the wrapper.
        fn observed_rate(self: @ContractState, config: ScaledConfig) -> u128 {
            let wrapper = IERC4626Dispatcher { contract_address: config.wrapper };
            let shares: u256 = pow_10(config.share_decimals.into());
            let rate = u256_mul_div(
                wrapper.convert_to_assets(shares), SCALE, pow_10(config.underlying_decimals.into()), Rounding::Floor,
            );
            rate.try_into().expect('anchor-rate-overflow')
        }
    }

    #[abi(embed_v0)]
    impl OracleImpl of IOracle<ContractState> {
        /// Returns the current price for an asset and the validity status of the price.
        /// Never reverts: a failed, stale or out of bounds source is reported as invalid.
        /// # Arguments
        /// * `asset` - address of the asset
        /// # Returns
        /// * `AssetPrice` - latest price of the asset and its validity
        fn price(self: @ContractState, asset: ContractAddress) -> AssetPrice {
            self.resolve(asset, false)
        }
    }

    #[abi(embed_v0)]
    impl PriceGuardImpl of IPriceGuard<ContractState> {
        /// Whether a pool that enabled the guard may liquidate against, or let a position take on
        /// risk at, the current price of `asset` (§6.7). Two checks, each switched on per asset by a
        /// non-zero threshold in its `GuardConfig`:
        /// * deviation: the Pragma reference is valid and further than `max_deviation` from the
        ///   routed price. A dead, stale or unset reference measures nothing and passes, so a broken
        ///   reference can never block liquidations by itself going dark. A composite route must
        ///   pass this check for its quote or base leg too: the leg's routed price against the leg's
        ///   own reference, under the leg's own `max_deviation`, passing in the same cases.
        /// * jump: a Chainlink leg of the route moved more than its `max_jump` within its
        ///   `jump_hold` — the asset's own feed and, for a composite route, the quote or base leg
        ///   under that leg's own config. An unreadable history passes, with one exception: a leg
        ///   whose feed started a new phase inside the hold is held until `jump_hold` after that
        ///   phase's first round, since a move across the switch cannot be measured (`feed_jump`).
        ///
        /// Never reverts: every source read is isolated as in `price()`. Unlike `price()` it is not
        /// a validity statement — the pool asserts validity separately — and it does not change what
        /// `price()` returns.
        fn price_check(self: @ContractState, asset: ContractAddress) -> PriceCheck {
            let config = self.guard_configs.read(asset);

            let (deviation, has_reference) = if config.max_deviation == 0 {
                (0, false)
            } else {
                self.deviation_of(asset)
            };
            let deviation_passes = !has_reference || deviation <= config.max_deviation.into();

            // the legs whose feed can move the routed price: one level, mirroring `resolve`
            let mut legs: Array<ContractAddress> = array![];
            // the quote or base leg a composite route is multiplied by; none for a terminal route
            let mut composed_leg: Option<ContractAddress> = Option::None;
            match self.routes.read(asset) {
                PriceRouteKind::Chainlink => {
                    legs.append(asset);
                    let quote_asset = self.chainlink_configs.read(asset).quote_asset;
                    if quote_asset.is_non_zero() {
                        legs.append(quote_asset);
                        composed_leg = Option::Some(quote_asset);
                    }
                },
                PriceRouteKind::Scaled => {
                    let base_asset = self.scaled_configs.read(asset).base_asset;
                    legs.append(base_asset);
                    composed_leg = Option::Some(base_asset);
                },
                _ => {},
            }

            // A composite is priced off its leg, so a leg price that the leg's own deviation check
            // rejects must not be confirmed through the composite: a pair listing the composite but
            // not the leg never asks about the leg, and the composite's own reference may be unset,
            // dark or under a looser bound. The leg is measured against its own reference under its
            // own config; as for the asset itself, a check that is off or measures nothing passes.
            let mut leg_deviation_passes = true;
            if let Option::Some(leg) = composed_leg {
                let leg_config = self.guard_configs.read(leg);
                if leg_config.max_deviation != 0 {
                    let (leg_deviation, leg_has_reference) = self.deviation_of(leg);
                    leg_deviation_passes = !leg_has_reference || leg_deviation <= leg_config.max_deviation.into();
                }
            }

            let mut jump_passes = true;
            let mut jump: u256 = 0;
            let mut any_checked = false;
            let mut all_have_history = true;
            for leg in legs {
                let (passes, leg_jump, leg_has_history, checked) = self.leg_jump(leg);
                if !checked {
                    continue;
                }
                any_checked = true;
                jump_passes = jump_passes && passes;
                all_have_history = all_have_history && leg_has_history;
                if leg_jump > jump {
                    jump = leg_jump;
                }
            }

            PriceCheck {
                confirmed: deviation_passes && leg_deviation_passes && jump_passes,
                deviation,
                has_reference,
                jump,
                has_history: any_checked && all_have_history,
            }
        }
    }

    #[abi(embed_v0)]
    impl OracleV2Impl of IOracleV2<ContractState> {
        fn route_kind(self: @ContractState, asset: ContractAddress) -> PriceRouteKind {
            self.routes.read(asset)
        }

        fn chainlink_config(self: @ContractState, asset: ContractAddress) -> ChainlinkConfig {
            self.chainlink_configs.read(asset)
        }

        fn scaled_config(self: @ContractState, asset: ContractAddress) -> ScaledConfig {
            self.scaled_configs.read(asset)
        }

        fn pragma_config(self: @ContractState, asset: ContractAddress) -> OracleConfig {
            self.pragma_configs.read(asset)
        }

        fn pragma_oracle(self: @ContractState) -> ContractAddress {
            self.pragma_oracle.read()
        }

        fn route_timelock(self: @ContractState) -> u64 {
            self.route_timelock.read()
        }

        fn pending_route_change(self: @ContractState, asset: ContractAddress) -> (bool, PriceRouteKind, u64) {
            (self.pending_active.read(asset), self.pending_kinds.read(asset), self.pending_etas.read(asset))
        }

        fn dependents(self: @ContractState, asset: ContractAddress) -> u32 {
            self.dependents.read(asset)
        }

        fn price_terminal(self: @ContractState, asset: ContractAddress) -> AssetPrice {
            self.resolve(asset, true)
        }

        fn conversion_rate(self: @ContractState, asset: ContractAddress) -> (u256, bool) {
            if self.routes.read(asset) != PriceRouteKind::Scaled {
                return (0, false);
            }
            self.conversion_rate_of(self.scaled_configs.read(asset))
        }

        fn reference_pragma_config(self: @ContractState, asset: ContractAddress) -> OracleConfig {
            self.reference_pragma_configs.read(asset)
        }

        fn reference_price(self: @ContractState, asset: ContractAddress) -> AssetPrice {
            self.price_pragma(self.reference_pragma_configs.read(asset))
        }

        /// Deviation between the reference and the price the pools actually read, relative to the
        /// smaller of the two, so that it depends only on their ratio and not on which source reads
        /// higher. It can exceed 100% (a reference at half the routed price reads 100%, as does one
        /// at double), while `max_deviation` stays capped at 100% by `set_guard_config`; a gap too
        /// large to represent reads as the largest u256.
        /// Deliberately never an invalidation rule: an invalid price blocks every action on
        /// the pair, repayments included (§6.0), so a rule that fires whenever two sources drift
        /// apart would freeze markets on ordinary feed lag and hand anyone able to move one source a
        /// way to freeze them on demand. The guard (§6.7) uses the same measurement more narrowly:
        /// past a per-asset bound it holds liquidations and risk-raising actions in pools that opted
        /// in, and nothing else; a sustained deviation still resolves to a pool pause by the
        /// `pausing_agent`.
        fn reference_deviation(self: @ContractState, asset: ContractAddress) -> (u256, bool) {
            self.deviation_of(asset)
        }

        fn guard_config(self: @ContractState, asset: ContractAddress) -> GuardConfig {
            self.guard_configs.read(asset)
        }

        /// Lists a new asset. Only valid for an asset that has never been listed, so listing can never
        /// affect an existing market; every later change, reactivating a deactivated asset included,
        /// goes through `propose_*` / `apply`.
        fn add_chainlink_asset(ref self: ContractState, asset: ContractAddress, config: ChainlinkConfig) {
            self.assert_manager();
            self.assert_unrouted(asset);
            let config = self.validated_chainlink_config(asset, config);
            self.chainlink_configs.write(asset, config);
            self.emit(SetChainlinkConfig { asset, pending: false, config });
            self.set_route(asset, PriceRouteKind::Chainlink);
            // a never-listed asset had no leg; count the one it starts with
            self.move_dependent(Zero::zero(), self.route_leg(asset));
        }

        fn add_scaled_asset(ref self: ContractState, asset: ContractAddress, config: ScaledConfig) {
            self.assert_manager();
            self.assert_unrouted(asset);
            let config = self.validated_scaled_config(asset, config);
            self.scaled_configs.write(asset, config);
            self.emit(SetScaledConfig { asset, pending: false, config });
            self
                .emit(
                    SetAnchor {
                        asset, previous_ref_rate: 0, ref_rate: config.ref_rate, ref_timestamp: config.ref_timestamp,
                    },
                );
            self.set_route(asset, PriceRouteKind::Scaled);
            self.move_dependent(Zero::zero(), self.route_leg(asset));
        }

        fn add_pragma_asset(ref self: ContractState, asset: ContractAddress, config: OracleConfig) {
            self.assert_manager();
            self.assert_unrouted(asset);
            let config = self.validated_pragma_config(config);
            self.pragma_configs.write(asset, config);
            self.emit(SetPragmaConfig { asset, pending: false, config });
            self.set_route(asset, PriceRouteKind::Pragma);
        }

        fn propose_chainlink_route(ref self: ContractState, asset: ContractAddress, config: ChainlinkConfig) {
            self.assert_manager();
            let config = self.validated_chainlink_config(asset, config);
            self.pending_chainlink_configs.write(asset, config);
            self.propose(asset, PriceRouteKind::Chainlink);
            self.emit(SetChainlinkConfig { asset, pending: true, config });
        }

        fn propose_scaled_route(ref self: ContractState, asset: ContractAddress, config: ScaledConfig) {
            self.assert_manager();
            let config = self.validated_scaled_config(asset, config);
            self.pending_scaled_configs.write(asset, config);
            self.propose(asset, PriceRouteKind::Scaled);
            self.emit(SetScaledConfig { asset, pending: true, config });
        }

        fn propose_pragma_route(ref self: ContractState, asset: ContractAddress, config: OracleConfig) {
            self.assert_manager();
            let config = self.validated_pragma_config(config);
            self.pending_pragma_configs.write(asset, config);
            self.propose(asset, PriceRouteKind::Pragma);
            self.emit(SetPragmaConfig { asset, pending: true, config });
        }

        /// Deactivates `asset`. Its route becomes `None`, which prices it
        /// `{ value: 0, is_valid: false }` and so freezes every pair listing it — the same blast
        /// radius as any other route change, hence the same timelock. The typed config is left in
        /// place, so reactivating is a matter of proposing the kind again. The pool's `pausing_agent`
        /// remains the fast emergency path.
        fn propose_none_route(ref self: ContractState, asset: ContractAddress) {
            self.assert_manager();
            assert!(self.routes.read(asset) != PriceRouteKind::None, "route-not-set");
            self.propose(asset, PriceRouteKind::None);
        }

        /// Applies a route change once its timelock has elapsed and before it expires. The quote or
        /// base leg of a composite config was terminal when the change was proposed; it is checked
        /// again here, since the leg's own route may have changed in between, so that a change that can
        /// only price invalid fails loudly instead of landing.
        ///
        /// The same holds in the other direction. A change that leaves `asset` without a terminal
        /// route (`None`, `Scaled`, or Chainlink with a `quote_asset`) is refused while a live
        /// composite stands on `asset`, since every such composite would price invalid from this
        /// call on with its own config untouched. A change between terminal routes (another USD
        /// feed, Chainlink to Pragma or back) is not affected. The check is made here and not when
        /// the change is proposed, so that the dependents' changes and the leg's change can be
        /// proposed together and wait out one timelock side by side; they only have to be applied
        /// in order, dependents first, which fits in one multicall.
        fn apply_route_change(ref self: ContractState, asset: ContractAddress) {
            self.assert_manager();
            assert!(self.pending_active.read(asset), "no-pending-route-change");
            let kind = self.pending_kinds.read(asset);
            let eta = self.pending_etas.read(asset);
            let now = get_block_timestamp();
            assert!(now >= eta, "route-change-timelocked");
            assert!(now <= eta + ROUTE_CHANGE_GRACE, "route-change-expired");

            // the leg of the route being replaced, read before any config is overwritten
            let old_leg = self.route_leg(asset);

            match kind {
                // a delisting stages no config
                PriceRouteKind::None => { self.assert_no_dependents(asset); },
                PriceRouteKind::Chainlink => {
                    let config = self.pending_chainlink_configs.read(asset);
                    if config.quote_asset.is_non_zero() {
                        self.assert_no_dependents(asset);
                        self.assert_terminal_route(config.quote_asset);
                    }
                    self.chainlink_configs.write(asset, config);
                    self.emit(SetChainlinkConfig { asset, pending: false, config });
                },
                PriceRouteKind::Scaled => {
                    self.assert_no_dependents(asset);
                    // re-anchor on application: the anchor taken at proposal time is stale by the
                    // length of the timelock. `write_anchor` re-checks the anchor against the
                    // ceiling, which the staged config was only checked against at proposal time.
                    let staged = self.pending_scaled_configs.read(asset);
                    self.assert_terminal_route(staged.base_asset);
                    let config = self.write_anchor(asset, staged);
                    self.emit(SetScaledConfig { asset, pending: false, config });
                },
                PriceRouteKind::Pragma => {
                    let config = self.pending_pragma_configs.read(asset);
                    self.pragma_configs.write(asset, config);
                    self.emit(SetPragmaConfig { asset, pending: false, config });
                },
            }

            self.clear_pending(asset, kind);
            self.set_route(asset, kind);
            self.move_dependent(old_leg, self.route_leg(asset));
        }

        fn cancel_route_change(ref self: ContractState, asset: ContractAddress) {
            self.assert_manager();
            assert!(self.pending_active.read(asset), "no-pending-route-change");
            let kind = self.pending_kinds.read(asset);
            let eta = self.pending_etas.read(asset);
            self.clear_pending(asset, kind);
            self.emit(CancelRouteChange { asset, kind, eta });
        }

        /// Re-anchors to the rate the wrapper currently reports. It takes that rate from the wrapper
        /// rather than from an argument, so it grants no free parameter: moving the anchor requires
        /// moving the wrapper itself.
        ///
        /// Deliberately manager gated rather than permissionless. Each refresh restates the floor as
        /// `ref_rate * min_rate_ratio`, so repeated refreshes walk the floor down multiplicatively
        /// and a decline the cone rejects in one step passes in several. There is no `min_rate` to
        /// stop that the way `max_rate` caps the ceiling, so the floor is only a real bound while
        /// re-anchoring is a reviewed action.
        ///
        /// Equally deliberately, it does *not* require the observed rate to be inside the current
        /// cone. Refusing an out of cone rate would leave a genuine loss event recoverable only by a
        /// timelocked route change, i.e. a full delay of frozen markets on exactly the pairs the
        /// loss already hurt.
        fn reanchor(ref self: ContractState, asset: ContractAddress) {
            self.assert_manager();
            assert!(self.routes.read(asset) == PriceRouteKind::Scaled, "not-a-scaled-route");
            self.write_anchor(asset, self.scaled_configs.read(asset));
        }

        /// Immediate rather than timelocked: the reference never reaches `price()`, so changing it
        /// cannot reprice collateral. It does feed the guard's deviation check (§6.7), so the worst a
        /// wrong reference does is a false alert plus, in pools that enabled the guard, a hold on
        /// liquidations and risk-raising actions — never a repricing, and never a block on deposits
        /// or repayments. That hold is undone at once, by fixing or clearing the reference here or
        /// by the curator switching the pool's guard off, which is why this stays immediate: it is
        /// the lever for a reference that has itself gone wrong. A zero `pragma_key` clears it (and
        /// with it the deviation check); anything else must pass the same checks as a Pragma route.
        fn set_reference_pragma_config(ref self: ContractState, asset: ContractAddress, config: OracleConfig) {
            self.assert_manager();
            assert!(asset.is_non_zero(), "invalid-zero-asset");
            let config = if config.pragma_key.is_zero() {
                zero_pragma_config()
            } else {
                // the guard passes a *stale* reference only if the reference can go stale: without a
                // timeout (or a source floor) a reference whose publishers stopped keeps measuring, and
                // holds guarded actions for as long as the routed price drifts from the frozen value
                assert!(config.timeout != 0, "reference-timeout-must-be-set");
                assert!(config.number_of_sources != 0, "reference-sources-must-be-set");
                self.validated_pragma_config(config)
            };
            self.reference_pragma_configs.write(asset, config);
            self.emit(SetReferencePragmaConfig { asset, config });
        }

        /// Sets the guard thresholds of `asset` (§6.7). Immediate rather than timelocked, for the
        /// same reason as the reference: thresholds never reach `price()`, so no setting can reprice
        /// collateral. Too tight a threshold holds liquidations and risk-raising actions (which the
        /// curator can lift by switching the pool's guard off); too loose a one disables a check,
        /// which leaves the pool where it would be without the guard. During an incident this is
        /// the lever for loosening a threshold that holds a genuine move.
        fn set_guard_config(ref self: ContractState, asset: ContractAddress, config: GuardConfig) {
            self.assert_manager();
            assert!(asset.is_non_zero(), "invalid-zero-asset");
            let scale: u128 = SCALE.try_into().unwrap();
            assert!(config.max_deviation <= scale, "invalid-max-deviation");
            assert!(config.max_jump <= scale, "invalid-max-jump");
            assert!(config.jump_hold <= MAX_JUMP_HOLD, "invalid-jump-hold");
            // a threshold without a window never fires, and a window without a threshold measures
            // nothing: either is a configuration mistake rather than a way to switch the check off
            assert!((config.max_jump == 0) == (config.jump_hold == 0), "jump-hold-mismatch");
            self.guard_configs.write(asset, config);
            self.emit(SetGuardConfig { asset, config });
        }

        fn manager(self: @ContractState) -> ContractAddress {
            self.manager.read()
        }

        fn pending_manager(self: @ContractState) -> ContractAddress {
            self.pending_manager.read()
        }

        fn nominate_manager(ref self: ContractState, pending_manager: ContractAddress) {
            self.assert_manager();
            self.pending_manager.write(pending_manager);
            self.emit(NominateManager { pending_manager });
        }

        fn accept_manager_ownership(ref self: ContractState) {
            let new_manager = self.pending_manager.read();
            assert!(get_caller_address() == new_manager, "caller-not-new-manager");

            let previous_manager = self.manager.read();
            self.pending_manager.write(Zero::zero());
            self.manager.write(new_manager);
            self.emit(SetManager { manager: new_manager, previous_manager });
        }

        fn upgrade_name(self: @ContractState) -> felt252 {
            'Vesu Oracle V2'
        }

        fn upgrade(
            ref self: ContractState,
            new_implementation: ClassHash,
            eic_implementation_data: Option<(ClassHash, Span<felt252>)>,
        ) {
            self.ownable.assert_only_owner();

            let mut eic_class_hash = Option::None;
            if let Some((eic_implementation, eic_data)) = eic_implementation_data {
                IEICLibraryDispatcher { class_hash: eic_implementation }.eic_initialize(eic_data);
                eic_class_hash = Option::Some(eic_implementation);
            }
            replace_class_syscall(new_implementation).unwrap_syscall();
            // Check to prevent mistakes when upgrading the contract
            let new_name = IOracleV2Dispatcher { contract_address: get_contract_address() }.upgrade_name();
            assert(new_name == self.upgrade_name(), 'invalid upgrade name');
            self.emit(ContractUpgraded { new_implementation, eic_implementation: eic_class_hash });
        }
    }
}
