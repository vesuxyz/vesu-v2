#[cfg(test)]
mod TestOracleV2 {
    use core::num::traits::Zero;
    use openzeppelin::token::erc20::{ERC20ABIDispatcher as IERC20Dispatcher, ERC20ABIDispatcherTrait};
    use openzeppelin::utils::math::{Rounding, u256_mul_div};
    use snforge_std::{
        CheatSpan, DeclareResultTrait, EventSpyAssertionsTrait, cheat_caller_address, declare, load, map_entry_address,
        spy_events, start_cheat_block_timestamp_global, store,
    };
    use starknet::{ContractAddress, contract_address_const, get_block_timestamp};
    use vesu::common::is_collateralized;
    use vesu::data_model::{
        Amount, AmountDenomination, AssetParams, LiquidatePositionParams, ModifyPositionParams, PairConfig,
    };
    use vesu::interest_rate_model::InterestRateConfig;
    use vesu::oracle::{
        IOracleDispatcher, IOracleDispatcherTrait, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait, OracleConfig,
    };
    use vesu::oracle_v2::{
        ChainlinkConfig, IOracleV2Dispatcher, IOracleV2DispatcherTrait, MAX_ANCHOR_HEADROOM, MAX_ROUTE_TIMELOCK,
        MIN_ROUTE_TIMELOCK, OracleV2, PriceRouteKind, ROUTE_CHANGE_GRACE, ScaledConfig,
    };
    use vesu::pool::{IPoolDispatcher, IPoolDispatcherTrait};
    // the summary-stats contract is still a constructor argument of the *legacy* oracle, which the
    // shadow parity tests deploy; the router itself no longer reads it
    use vesu::test::mock_oracle::{
        IMockPragmaOracleDispatcher, IMockPragmaOracleDispatcherTrait, IMockPragmaSummaryDispatcher,
    };
    use vesu::test::mock_oracle_v2::{
        IMockChainlinkFeedDispatcher, IMockChainlinkFeedDispatcherTrait, IMockERC4626Dispatcher,
        IMockERC4626DispatcherTrait, IMockOracleV2UpgradeDispatcher, IMockOracleV2UpgradeDispatcherTrait,
        IMockWrapperTokenDispatcher, IMockWrapperTokenDispatcherTrait,
    };
    use vesu::test::setup_v2::{deploy_asset_with_decimals, deploy_contract, deploy_with_args};
    use vesu::units::{PERCENT, SCALE};
    use vesu::vendor::pragma::AggregationMode;

    const TIMELOCK: u64 = 86400; // 24h
    const START_TIME: u64 = 1_000_000;
    const PRAGMA_KEY: felt252 = 'ASSET/USD';

    /// For values derived through floor-rounded arithmetic, where a few wei of difference is expected.
    fn assert_approx(actual: u256, expected: u256, tolerance: u256, message: ByteArray) {
        let delta = if actual > expected {
            actual - expected
        } else {
            expected - actual
        };
        assert!(delta <= tolerance, "{}: {} vs {}", message, actual, expected);
    }

    fn owner() -> ContractAddress {
        contract_address_const::<'owner'>()
    }

    fn manager() -> ContractAddress {
        contract_address_const::<'manager'>()
    }

    fn alice() -> ContractAddress {
        contract_address_const::<'alice'>()
    }

    #[derive(Copy, Drop)]
    struct Env {
        oracle: IOracleV2Dispatcher,
        price_oracle: IOracleDispatcher,
        pragma: IMockPragmaOracleDispatcher,
        summary: IMockPragmaSummaryDispatcher,
    }

    fn setup() -> Env {
        start_cheat_block_timestamp_global(START_TIME);
        let pragma = IMockPragmaOracleDispatcher { contract_address: deploy_contract("MockPragmaOracle") };
        let summary = IMockPragmaSummaryDispatcher { contract_address: deploy_contract("MockPragmaSummary") };
        let address = deploy_with_args(
            "OracleV2", array![owner().into(), manager().into(), pragma.contract_address.into(), TIMELOCK.into()],
        );
        Env {
            oracle: IOracleV2Dispatcher { contract_address: address },
            price_oracle: IOracleDispatcher { contract_address: address },
            pragma,
            summary,
        }
    }

    fn deploy_feed(decimals: u8, answer: u128) -> IMockChainlinkFeedDispatcher {
        IMockChainlinkFeedDispatcher {
            contract_address: deploy_with_args("MockChainlinkFeed", array![decimals.into(), answer.into()]),
        }
    }

    fn deploy_wrapper(asset: ContractAddress, decimals: u8, assets_per_share: u256) -> IMockERC4626Dispatcher {
        IMockERC4626Dispatcher {
            contract_address: deploy_with_args(
                "MockERC4626",
                array![asset.into(), decimals.into(), assets_per_share.low.into(), assets_per_share.high.into()],
            ),
        }
    }

    fn chainlink_config(feed: ContractAddress, max_staleness: u64, quote_asset: ContractAddress) -> ChainlinkConfig {
        ChainlinkConfig { feed, feed_decimals: 0, max_staleness, quote_asset }
    }

    fn scaled_config(
        base_asset: ContractAddress, wrapper: ContractAddress, max_growth_per_second: u128, max_rate: u128,
    ) -> ScaledConfig {
        ScaledConfig {
            base_asset,
            wrapper,
            share_decimals: 0,
            underlying_decimals: 0,
            ref_rate: 0,
            ref_timestamp: 0,
            max_growth_per_second,
            min_rate_ratio: 990_000_000_000_000_000, // 0.99
            max_rate,
            anchor_headroom: 0,
        }
    }

    fn add_chainlink(env: Env, asset: ContractAddress, config: ChainlinkConfig) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.add_chainlink_asset(asset, config);
    }

    fn add_scaled(env: Env, asset: ContractAddress, config: ScaledConfig) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.add_scaled_asset(asset, config);
    }

    fn add_pragma(env: Env, asset: ContractAddress, config: OracleConfig) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.add_pragma_asset(asset, config);
    }

    /// USD denominated 8 decimal feed and a matching terminal route, the base of most fixtures
    fn setup_usd_asset(env: Env, decimals: u32, answer: u128) -> (ContractAddress, IMockChainlinkFeedDispatcher) {
        let asset = deploy_asset_with_decimals(alice(), decimals).contract_address;
        let feed = deploy_feed(8, answer);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        (asset, feed)
    }

    // ------------------------------------------------------------------------------------------
    // §11.1 Chainlink leg
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_chainlink_scales_answer_to_scale() {
        let env = setup();
        // 8 decimal feed reporting 3000.00000000
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        let price = env.price_oracle.price(asset);
        assert!(price.value == 3000 * SCALE, "8-decimal feed not scaled to SCALE");
        assert!(price.is_valid, "price should be valid");

        // an 18 decimal feed reporting the same price scales identically
        let other = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(18, 3000_000_000_000_000_000_000);
        add_chainlink(env, other, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        assert!(env.price_oracle.price(other).value == 3000 * SCALE, "18-decimal feed not scaled to SCALE");
    }

    #[test]
    fn test_chainlink_staleness_boundary() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);

        // exactly at the bound is still valid
        feed.set_updated_at(START_TIME);
        start_cheat_block_timestamp_global(START_TIME + 3600);
        assert!(env.price_oracle.price(asset).is_valid, "price at the staleness bound should be valid");

        // one second past it is not
        start_cheat_block_timestamp_global(START_TIME + 3601);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "price past the staleness bound should be invalid");
        assert!(price.value == SCALE, "a stale price is still reported, only flagged");
    }

    #[test]
    fn test_chainlink_disabled_staleness_check() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 0, Zero::zero()));

        feed.set_updated_at(START_TIME);
        start_cheat_block_timestamp_global(START_TIME + 10 * 86400);
        assert!(env.price_oracle.price(asset).is_valid, "max_staleness == 0 disables the check");
    }

    #[test]
    fn test_chainlink_future_updated_at_is_clamped() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);

        feed.set_updated_at(START_TIME + 10_000);
        let price = env.price_oracle.price(asset);
        assert!(price.is_valid, "future dated updated_at must clamp the delta to 0");
        assert!(price.value == SCALE, "price not returned");
    }

    #[test]
    fn test_chainlink_zero_answer_is_invalid() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);

        feed.set_answer(0);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "zero answer must be invalid");
        assert!(price.value == 0, "zero answer must not report a value");
    }

    #[test]
    fn test_chainlink_incomplete_round_is_invalid() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);

        feed.set_updated_at(0);
        assert!(!env.price_oracle.price(asset).is_valid, "updated_at == 0 must be invalid");
    }

    // ------------------------------------------------------------------------------------------
    // §11.2 Shadow parity: the legacy Pragma kind reproduces `oracle.cairo`
    // ------------------------------------------------------------------------------------------

    fn deploy_legacy_oracle(env: Env) -> IPragmaOracleDispatcher {
        IPragmaOracleDispatcher {
            contract_address: deploy_with_args(
                "Oracle",
                array![
                    owner().into(),
                    manager().into(),
                    env.pragma.contract_address.into(),
                    env.summary.contract_address.into(),
                ],
            ),
        }
    }

    fn assert_shadow_parity(env: Env, legacy: IPragmaOracleDispatcher, asset: ContractAddress, message: ByteArray) {
        let new_price = env.price_oracle.price(asset);
        let old_price = IOracleDispatcher { contract_address: legacy.contract_address }.price(asset);
        assert!(new_price.value == old_price.value, "{}: value mismatch", message);
        assert!(new_price.is_valid == old_price.is_valid, "{}: validity mismatch", message);
    }

    #[test]
    fn test_shadow_parity_with_legacy_oracle() {
        let env = setup();
        let legacy = deploy_legacy_oracle(env);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;

        let config = OracleConfig {
            pragma_key: PRAGMA_KEY,
            timeout: 3600,
            number_of_sources: 2,
            start_time_offset: 0,
            time_window: 0,
            aggregation_mode: AggregationMode::Median,
        };
        add_pragma(env, asset, config);
        cheat_caller_address(legacy.contract_address, manager(), CheatSpan::TargetCalls(1));
        legacy.add_asset(asset, config);

        env.pragma.set_price(PRAGMA_KEY, 2 * SCALE.try_into().unwrap());
        env.pragma.set_last_updated_timestamp(PRAGMA_KEY, START_TIME);
        assert_shadow_parity(env, legacy, asset, "fresh price");
        assert!(env.price_oracle.price(asset).value == 2 * SCALE, "price not scaled");

        // stale
        start_cheat_block_timestamp_global(START_TIME + 3601);
        assert_shadow_parity(env, legacy, asset, "stale price");
        assert!(!env.price_oracle.price(asset).is_valid, "stale price should be invalid");
        start_cheat_block_timestamp_global(START_TIME);

        // too few sources
        env.pragma.set_num_sources_aggregated(PRAGMA_KEY, 1);
        assert_shadow_parity(env, legacy, asset, "insufficient sources");
        assert!(!env.price_oracle.price(asset).is_valid, "insufficient sources should be invalid");
        env.pragma.set_num_sources_aggregated(PRAGMA_KEY, 2);

        // zero price
        env.pragma.set_price(PRAGMA_KEY, 0);
        assert_shadow_parity(env, legacy, asset, "zero price");
        assert!(!env.price_oracle.price(asset).is_valid, "zero price should be invalid");
    }

    /// The one deliberate divergence from `oracle.cairo`: it accepts a summary-stats TWAP config and
    /// this router does not implement that path at all. The config is rejected at write time rather
    /// than ignored, so an asset cannot end up reading spot through a config that says TWAP. Migrating
    /// such an asset (§10, step 1) means zeroing both fields and accepting the spot answer.
    #[test]
    #[should_panic(expected: "pragma-twap-not-supported")]
    fn test_pragma_twap_config_is_rejected() {
        let env = setup();
        let legacy = deploy_legacy_oracle(env);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;

        let config = OracleConfig {
            pragma_key: PRAGMA_KEY,
            timeout: 3600,
            number_of_sources: 2,
            start_time_offset: 100,
            time_window: 50,
            aggregation_mode: AggregationMode::Median,
        };
        // the legacy oracle takes it, which is what makes the divergence worth pinning
        cheat_caller_address(legacy.contract_address, manager(), CheatSpan::TargetCalls(1));
        legacy.add_asset(asset, config);

        add_pragma(env, asset, config);
    }

    #[test]
    #[should_panic(expected: "pragma-twap-not-supported")]
    fn test_pragma_twap_config_is_rejected_on_a_route_change_too() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_pragma_route(
                asset,
                OracleConfig {
                    pragma_key: PRAGMA_KEY,
                    timeout: 3600,
                    number_of_sources: 2,
                    start_time_offset: 100,
                    time_window: 50,
                    aggregation_mode: AggregationMode::Median,
                },
            );
    }

    #[test]
    fn test_unconfigured_asset_is_invalid_not_reverting() {
        let env = setup();
        // the legacy oracle reverts here with "invalid-pragma-key"; the router reports invalid,
        // which pool.add_asset still refuses to list
        let price = env.price_oracle.price(contract_address_const::<'unknown'>());
        assert!(!price.is_valid, "unconfigured asset must be invalid");
        assert!(price.value == 0, "unconfigured asset must have no value");
    }

    // ------------------------------------------------------------------------------------------
    // §11.3 Scaled leg
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_scaled_matching_decimals() {
        let env = setup();
        // underlying at $2, wrapper worth 1.1 underlying
        let (underlying, _) = setup_usd_asset(env, 18, 200_000_000);
        let wrapper = deploy_wrapper(underlying, 18, 1_100_000_000_000_000_000);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));

        let (rate, rate_is_valid) = env.oracle.conversion_rate(asset);
        assert!(rate == 1_100_000_000_000_000_000, "conversion rate not normalised to SCALE");
        assert!(rate_is_valid, "conversion rate should be within bounds");

        let price = env.price_oracle.price(asset);
        assert!(price.value == 2 * SCALE * 11 / 10, "composed price incorrect");
        assert!(price.is_valid, "composed price should be valid");
    }

    #[test]
    fn test_scaled_mismatched_decimals() {
        let env = setup();
        // 8 decimal underlying at $100_000, 18 decimal share worth 1.02 underlying.
        // Normalising by the share decimals instead of the underlying decimals would understate
        // the rate by 10^10 — this is the case no live wrapper would catch.
        let (underlying, _) = setup_usd_asset(env, 8, 10_000_000_000_000);
        let wrapper = deploy_wrapper(underlying, 18, 102_000_000);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));

        let (rate, _) = env.oracle.conversion_rate(asset);
        assert!(rate == 1_020_000_000_000_000_000, "rate must be normalised by the underlying decimals");

        let price = env.price_oracle.price(asset);
        assert!(price.value == 102_000 * SCALE, "composed price incorrect");
        assert!(price.is_valid, "composed price should be valid");
    }

    #[test]
    fn test_scaled_invalid_base_leg_invalidates_price() {
        let env = setup();
        let (underlying, feed) = setup_usd_asset(env, 18, 200_000_000);
        let wrapper = deploy_wrapper(underlying, 18, 1_100_000_000_000_000_000);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));

        feed.set_updated_at(START_TIME - 7200);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a stale base leg must invalidate the composed price");
    }

    // ------------------------------------------------------------------------------------------
    // Per-leg validation. `compose` is `ratio_is_valid && quote.is_valid && value != 0`, and the two
    // legs are checked by different code against different parameters: the ratio leg by its own kind's
    // rules, the quote leg by `price_terminal` running the quote asset's own full check set. Each of
    // the composite kinds therefore needs both directions exercised, or a leg whose checks are
    // silently skipped would still look correct in every other test.
    // ------------------------------------------------------------------------------------------

    /// Both legs of a composed *Chainlink* route, deterministically. Each leg carries its own
    /// `max_staleness`, so the two are checked against different bounds — a composite that inherited
    /// its quote asset's bound, or applied only one of the two, would pass a single-sided test.
    #[test]
    fn test_chainlink_composed_legs_are_checked_independently() {
        let env = setup();
        // ETH/USD at $3000 on a 1h bound, and a wstETH/ETH style feed at 1.2 ETH on a 25h bound
        let (eth, eth_feed) = setup_usd_asset(env, 18, 300_000_000_000);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio_feed = deploy_feed(8, 120_000_000);
        add_chainlink(env, asset, chainlink_config(ratio_feed.contract_address, 90000, eth));
        assert!(env.price_oracle.price(asset).value == 3600 * SCALE, "price should start out composed");

        // the ratio leg may be far older than the quote leg tolerates, and still be fine
        ratio_feed.set_updated_at(START_TIME - 80000);
        assert!(env.price_oracle.price(asset).is_valid, "the ratio leg must use its own 25h bound");

        // past its own bound it invalidates, while the quote leg is untouched
        ratio_feed.set_updated_at(START_TIME - 90001);
        assert!(!env.price_oracle.price(asset).is_valid, "a stale ratio leg must invalidate the composition");
        assert!(env.price_oracle.price(eth).is_valid, "the quote leg must be unaffected");

        // conversely: a fresh ratio leg and a stale quote leg
        ratio_feed.set_updated_at(START_TIME);
        eth_feed.set_updated_at(START_TIME - 7200);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a stale quote leg must invalidate the composition");
        // as above: stale surfaces a value, and the value is never the bare ratio
        assert!(price.value != SCALE * 12 / 10, "the bare wstETH/ETH style ratio must never be a USD price");

        // each leg's own non-zero check, too
        eth_feed.set_updated_at(START_TIME);
        ratio_feed.set_answer(0);
        assert!(!env.price_oracle.price(asset).is_valid, "a zero ratio leg must invalidate");
        ratio_feed.set_answer(120_000_000);
        eth_feed.set_answer(0);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a zero quote leg must invalidate");
        assert!(price.value == 0, "a zero quote leg must not report a value");
    }

    /// A deactivated quote asset prices `{ 0, false }`, and every composite standing on it would go
    /// invalid with it. The router therefore refuses to apply the deactivation while a live composite
    /// stands on the asset (§7). Covered for both composite kinds at once: each counts as a dependent.
    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_deactivating_a_quote_asset_is_refused_while_composites_stand_on_it() {
        let env = setup();
        let (base, _) = setup_usd_asset(env, 18, 200_000_000);

        // a Scaled route over `base`
        let wrapper = deploy_wrapper(base, 18, 1_100_000_000_000_000_000);
        let scaled_asset = wrapper.contract_address;
        add_scaled(
            env, scaled_asset, scaled_config(base, scaled_asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );

        // a composed Chainlink route quoted in `base`
        let chainlink_asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio_feed = deploy_feed(8, 120_000_000);
        add_chainlink(env, chainlink_asset, chainlink_config(ratio_feed.contract_address, 3600, base));

        for asset in array![scaled_asset, chainlink_asset] {
            assert!(env.price_oracle.price(asset).is_valid, "every composite must start out valid");
        }
        assert!(env.oracle.dependents(base) == 2, "both composites must count as dependents");

        // proposing is not refused, only applying is
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(base);
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(base);
    }

    // ------------------------------------------------------------------------------------------
    // Dependents of a leg (§7). `dependents(leg)` is the number of live composite routes standing on
    // `leg`. While it is non-zero the leg must keep a terminal route, so `apply_route_change` refuses
    // a deactivation or a composite route for it. The fixtures below call the composite `asset` and
    // the asset it stands on `leg`.
    // ------------------------------------------------------------------------------------------

    fn pass_timelock() {
        start_cheat_block_timestamp_global(get_block_timestamp() + TIMELOCK);
    }

    fn propose_none(env: Env, asset: ContractAddress) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
    }

    /// Proposes a Chainlink route on `feed`; terminal when `quote_asset` is zero.
    fn propose_chainlink(env: Env, asset: ContractAddress, feed: ContractAddress, quote_asset: ContractAddress) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed, 3600, quote_asset));
    }

    fn apply_change(env: Env, asset: ContractAddress) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    /// Applies the pending change of `asset` as the manager and requires the call to revert with
    /// `asset-has-dependents`, for the sequences that go on after a refusal.
    fn assert_apply_refused_for_dependents(env: Env, asset: ContractAddress) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        let result = starknet::syscalls::call_contract_syscall(
            env.oracle.contract_address, selector!("apply_route_change"), array![asset.into()].span(),
        );
        match result {
            Result::Ok(_) => panic!("the change must be refused while a composite stands on the asset"),
            Result::Err(panic_data) => {
                let mut expected = array![core::byte_array::BYTE_ARRAY_MAGIC];
                let reason: ByteArray = "asset-has-dependents";
                reason.serialize(ref expected);
                let mut matches = panic_data.len() >= expected.len();
                let mut i = 0;
                while matches && i != expected.len() {
                    matches = *panic_data.at(i) == *expected.at(i);
                    i += 1;
                }
                assert!(matches, "refused for another reason than asset-has-dependents");
            },
        }
    }

    /// A composed Chainlink asset at 1.2 `leg`, listed over `leg`.
    fn add_composite(env: Env, leg: ContractAddress) -> ContractAddress {
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio_feed = deploy_feed(8, 120_000_000);
        add_chainlink(env, asset, chainlink_config(ratio_feed.contract_address, 3600, leg));
        asset
    }

    /// A Scaled asset at 1.1 `leg`, listed over `leg`.
    fn add_scaled_over(env: Env, leg: ContractAddress) -> ContractAddress {
        let asset = deploy_wrapper(leg, 18, 1_100_000_000_000_000_000).contract_address;
        add_scaled(env, asset, scaled_config(leg, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));
        asset
    }

    /// The state the manager API no longer reaches still has to fail closed: `resolve` is the
    /// structural defence, for storage written around the API (an upgrade's initialiser, say). A leg
    /// forced to `None` in storage prices `{ 0, false }`, and both composite kinds on it go invalid
    /// rather than read through to a zero or to the bare ratio.
    #[test]
    fn test_a_leg_forced_to_none_in_storage_invalidates_every_composite_on_it() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let scaled_asset = add_scaled_over(env, leg);
        let chainlink_asset = add_composite(env, leg);
        for asset in array![scaled_asset, chainlink_asset] {
            assert!(env.price_oracle.price(asset).is_valid, "every composite must start out valid");
        }

        // `None` is the zero value of the route kind
        store(
            env.oracle.contract_address,
            map_entry_address(selector!("routes"), array![leg.into()].span()),
            array![0].span(),
        );
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::None, "fixture: the leg is deactivated");
        assert!(!env.price_oracle.price(leg).is_valid, "the leg is deactivated");

        for asset in array![scaled_asset, chainlink_asset] {
            let price = env.price_oracle.price(asset);
            assert!(!price.is_valid, "a composite over a deactivated leg must be invalid");
            assert!(price.value == 0, "must not fall back to the bare ratio");
        }
    }

    /// The leg stays valid on its own after such a change, which is what makes it easy to miss: only
    /// the composite on it would stop pricing, with its own config untouched.
    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_moving_a_leg_to_a_composite_route_is_refused_while_a_composite_stands_on_it() {
        let env = setup();
        let (leg, leg_feed) = setup_usd_asset(env, 18, 300_000_000_000);
        let (usd_asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let asset = add_composite(env, leg);
        assert!(env.price_oracle.price(asset).value == 3600 * SCALE, "price should start out composed");

        // `usd_asset` is terminal, so the proposal and the leg check at `apply` both pass
        propose_chainlink(env, leg, leg_feed.contract_address, usd_asset);
        pass_timelock();
        apply_change(env, leg);
    }

    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_moving_a_leg_to_a_scaled_route_is_refused_while_a_composite_stands_on_it() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 200_000_000);
        // the leg is an ERC-4626 share listed on a USD feed, so a Scaled route is open to it
        let leg = deploy_wrapper(underlying, 18, 1_100_000_000_000_000_000).contract_address;
        let leg_feed = deploy_feed(8, 220_000_000);
        add_chainlink(env, leg, chainlink_config(leg_feed.contract_address, 3600, Zero::zero()));
        add_composite(env, leg);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                leg, scaled_config(underlying, leg, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
            );
        pass_timelock();
        apply_change(env, leg);
    }

    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_deactivating_a_scaled_base_leg_is_refused() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        add_scaled_over(env, leg);
        assert!(env.oracle.dependents(leg) == 1, "the Scaled route must count as a dependent");

        propose_none(env, leg);
        pass_timelock();
        apply_change(env, leg);
    }

    /// A leg may still move between terminal routes with composites on it: another USD feed, Pragma,
    /// and back. Its composites reprice with it and keep pricing, and none of them stops being a
    /// dependent.
    #[test]
    fn test_a_terminal_route_change_of_a_leg_applies_and_its_composites_keep_pricing() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let chainlink_asset = add_composite(env, leg);
        let scaled_asset = add_scaled_over(env, leg);
        assert!(env.price_oracle.price(chainlink_asset).value == SCALE * 24 / 10, "price not set up");
        assert!(env.price_oracle.price(scaled_asset).value == SCALE * 22 / 10, "price not set up");

        // another USD feed, at $3
        let other_feed = deploy_feed(8, 300_000_000);
        propose_chainlink(env, leg, other_feed.contract_address, Zero::zero());
        pass_timelock();
        apply_change(env, leg);
        assert!(env.price_oracle.price(chainlink_asset).value == SCALE * 36 / 10, "composite not repriced");
        assert!(env.price_oracle.price(scaled_asset).value == SCALE * 33 / 10, "composite not repriced");

        // Chainlink to Pragma, at $2
        env.pragma.set_price(PRAGMA_KEY, 2 * SCALE.try_into().unwrap());
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_pragma_route(leg, pragma_config_with(3600, 2));
        pass_timelock();
        apply_change(env, leg);
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::Pragma, "the leg is on Pragma");
        assert!(env.price_oracle.price(chainlink_asset).value == SCALE * 24 / 10, "composite not repriced");
        assert!(env.price_oracle.price(scaled_asset).value == SCALE * 22 / 10, "composite not repriced");

        // and back to a USD feed
        propose_chainlink(env, leg, other_feed.contract_address, Zero::zero());
        pass_timelock();
        apply_change(env, leg);
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::Chainlink, "the leg is back on Chainlink");

        for asset in array![chainlink_asset, scaled_asset] {
            assert!(env.price_oracle.price(asset).is_valid, "a composite must price through every change");
        }
        assert!(env.oracle.dependents(leg) == 2, "a terminal change must not move the count");
    }

    #[test]
    fn test_a_leg_can_be_deactivated_once_its_composite_is() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let asset = add_composite(env, leg);

        propose_none(env, leg);
        pass_timelock();
        assert_apply_refused_for_dependents(env, leg);
        assert!(env.price_oracle.price(asset).is_valid, "a refused change must leave the composite priced");

        // the composite is deactivated first, a timelock later ...
        propose_none(env, asset);
        pass_timelock();
        apply_change(env, asset);
        assert!(env.oracle.dependents(leg) == 0, "a deactivated composite is no longer a dependent");

        // ... and the leg's own proposal, still inside its grace window, now applies
        apply_change(env, leg);
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::None, "leg not deactivated");
    }

    #[test]
    fn test_a_leg_can_turn_composite_once_its_composite_moved_to_another_leg() {
        let env = setup();
        let (leg, leg_feed) = setup_usd_asset(env, 18, 300_000_000_000);
        let (other_leg, _) = setup_usd_asset(env, 18, 100_000_000);
        let asset = add_composite(env, leg);
        let ratio_feed = env.oracle.chainlink_config(asset).feed;

        propose_chainlink(env, leg, leg_feed.contract_address, other_leg);
        pass_timelock();
        assert_apply_refused_for_dependents(env, leg);

        // the composite is requoted in `other_leg` ...
        propose_chainlink(env, asset, ratio_feed, other_leg);
        pass_timelock();
        apply_change(env, asset);
        assert!(env.oracle.dependents(leg) == 0 && env.oracle.dependents(other_leg) == 1, "dependent not moved");

        // ... which frees `leg` to become a composite on `other_leg` itself
        apply_change(env, leg);
        assert!(env.oracle.chainlink_config(leg).quote_asset == other_leg, "leg not made composite");
        assert!(env.oracle.dependents(other_leg) == 2, "both now stand on the other leg");
        for priced in array![asset, leg, other_leg] {
            assert!(env.price_oracle.price(priced).is_valid, "every asset must price after the sequence");
        }
    }

    /// The refusal is made at `apply` and not at proposal time, so retiring a leg costs one timelock,
    /// not two: the composite's change and the leg's change are proposed together and applied in
    /// order once both ETAs have passed.
    #[test]
    fn test_a_leg_and_its_composite_can_be_proposed_together_and_applied_in_order() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let asset = add_composite(env, leg);

        propose_none(env, asset);
        propose_none(env, leg);
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        apply_change(env, asset);
        apply_change(env, leg);

        assert!(env.oracle.route_kind(asset) == PriceRouteKind::None, "composite not deactivated");
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::None, "leg not deactivated");
        assert!(env.oracle.dependents(leg) == 0, "no dependent left");
    }

    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_applying_the_legs_change_before_its_composites_is_refused() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let asset = add_composite(env, leg);

        propose_none(env, asset);
        propose_none(env, leg);
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        apply_change(env, leg);
    }

    /// The count is checked when the change lands because it can grow after the proposal: listing is
    /// instant, and a composite listed over a leg whose deactivation is pending would otherwise be
    /// stranded at the ETA.
    #[test]
    #[should_panic(expected: "asset-has-dependents")]
    fn test_a_composite_listed_during_the_timelock_blocks_the_legs_pending_change() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);

        propose_none(env, leg);
        add_composite(env, leg);
        pass_timelock();
        apply_change(env, leg);
    }

    #[test]
    fn test_a_leg_with_two_composites_needs_both_gone() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let (other_leg, _) = setup_usd_asset(env, 18, 100_000_000);
        let chainlink_asset = add_composite(env, leg);
        let scaled_asset = add_scaled_over(env, leg);
        assert!(env.oracle.dependents(leg) == 2, "two composites stand on the leg");

        propose_none(env, leg);
        propose_none(env, scaled_asset);
        propose_chainlink(env, chainlink_asset, env.oracle.chainlink_config(chainlink_asset).feed, other_leg);
        pass_timelock();
        assert_apply_refused_for_dependents(env, leg);

        apply_change(env, scaled_asset);
        assert!(env.oracle.dependents(leg) == 1, "one composite left");
        assert_apply_refused_for_dependents(env, leg);

        apply_change(env, chainlink_asset);
        assert!(env.oracle.dependents(leg) == 0, "no composite left");
        apply_change(env, leg);
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::None, "leg not deactivated");
        assert!(env.price_oracle.price(chainlink_asset).is_valid, "the moved composite must keep pricing");
    }

    /// Requires `dependents` to read `first` for `first_leg` and `second` for `second_leg`, and every
    /// leg that has a dependent to resolve terminally: an asset with dependents is never composite
    /// or deactivated.
    fn assert_dependents(
        env: Env, first_leg: ContractAddress, first: u32, second_leg: ContractAddress, second: u32, step: ByteArray,
    ) {
        let (first_count, second_count) = (env.oracle.dependents(first_leg), env.oracle.dependents(second_leg));
        assert!(
            first_count == first && second_count == second,
            "{}: dependents are {} and {}",
            step,
            first_count,
            second_count,
        );
        for leg in array![first_leg, second_leg] {
            assert!(
                env.oracle.dependents(leg) == 0 || env.oracle.price_terminal(leg).is_valid,
                "{}: a leg with dependents must be terminal",
                step,
            );
        }
    }

    /// `dependents(leg)` equals the number of assets whose live route is a composite on `leg`, through
    /// every way a live route changes: listing, a move to another leg, a new config on the same leg, a
    /// move to a terminal kind, deactivation, and reactivation onto the same or another leg.
    #[test]
    fn test_dependents_counts_the_live_composites_on_each_leg() {
        let env = setup();
        let (first, _) = setup_usd_asset(env, 18, 200_000_000);
        let (second, _) = setup_usd_asset(env, 18, 100_000_000);
        assert_dependents(env, first, 0, second, 0, "a terminal listing");

        let asset = add_composite(env, first);
        let ratio_feed = env.oracle.chainlink_config(asset).feed;
        assert_dependents(env, first, 1, second, 0, "a composed Chainlink listing");
        let scaled_asset = add_scaled_over(env, first);
        assert_dependents(env, first, 2, second, 0, "a Scaled listing");
        assert!(env.oracle.dependents(asset) == 0 && env.oracle.dependents(scaled_asset) == 0, "nothing on these");

        // to another leg
        propose_chainlink(env, asset, ratio_feed, second);
        assert_dependents(env, first, 2, second, 0, "a proposal");
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 1, second, 1, "a move to another leg");

        // another ratio feed on the same leg
        propose_chainlink(env, asset, deploy_feed(8, 130_000_000).contract_address, second);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 1, second, 1, "a new config on the same leg");

        // to a terminal route, and back to a composite one
        propose_chainlink(env, asset, deploy_feed(8, 500_000_000).contract_address, Zero::zero());
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 1, second, 0, "a move to a terminal route");
        propose_chainlink(env, asset, ratio_feed, first);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 2, second, 0, "a move from a terminal route");

        // deactivated: the typed config stays behind and still names the leg, but no longer counts
        propose_none(env, asset);
        pass_timelock();
        apply_change(env, asset);
        assert!(env.oracle.chainlink_config(asset).quote_asset == first, "the config must survive deactivation");
        assert_dependents(env, first, 1, second, 0, "a deactivation");

        // reactivated onto the same leg
        propose_chainlink(env, asset, ratio_feed, first);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 2, second, 0, "a reactivation onto the same leg");

        // deactivated again and reactivated onto another leg: the old leg is not decremented twice
        propose_none(env, asset);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 1, second, 0, "a second deactivation");
        propose_chainlink(env, asset, ratio_feed, second);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, first, 1, second, 1, "a reactivation onto another leg");

        // a Scaled route re-proposed over the same base, and re-anchored
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                scaled_asset, scaled_config(first, scaled_asset, 2_000_000_000_000, 3 * SCALE.try_into().unwrap()),
            );
        pass_timelock();
        apply_change(env, scaled_asset);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(scaled_asset);
        assert_dependents(env, first, 1, second, 1, "a Scaled route change on the same base and a reanchor");

        // moved to another kind: the Scaled config stays behind and still names the base
        env.pragma.set_price(PRAGMA_KEY, 2 * SCALE.try_into().unwrap());
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_pragma_route(scaled_asset, pragma_config_with(3600, 2));
        pass_timelock();
        apply_change(env, scaled_asset);
        assert!(env.oracle.scaled_config(scaled_asset).base_asset == first, "the replaced config is left in place");
        assert_dependents(env, first, 0, second, 1, "a move from Scaled to Pragma");

        // deactivated from Pragma: nothing to decrement, although the Scaled config names `first`
        propose_none(env, scaled_asset);
        pass_timelock();
        apply_change(env, scaled_asset);
        assert_dependents(env, first, 0, second, 1, "a deactivation of a terminal route");

        // and back as a Scaled route
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                scaled_asset, scaled_config(first, scaled_asset, 2_000_000_000_000, 3 * SCALE.try_into().unwrap()),
            );
        pass_timelock();
        apply_change(env, scaled_asset);
        assert_dependents(env, first, 1, second, 1, "a reactivation as a Scaled route");

        for priced in array![asset, scaled_asset, first, second] {
            assert!(env.price_oracle.price(priced).is_valid, "every asset must price after the sequence");
        }
    }

    /// Only an applied change moves the count. A proposal that is cancelled, replaced or left to
    /// expire leaves it where it was, so the count can neither go stale nor run below zero later.
    #[test]
    fn test_a_cancelled_or_expired_proposal_leaves_the_dependents_alone() {
        let env = setup();
        let (leg, _) = setup_usd_asset(env, 18, 200_000_000);
        let (other_leg, _) = setup_usd_asset(env, 18, 100_000_000);
        let asset = add_composite(env, leg);
        let ratio_feed = env.oracle.chainlink_config(asset).feed;

        // a move to another leg, cancelled
        propose_chainlink(env, asset, ratio_feed, other_leg);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);
        assert_dependents(env, leg, 1, other_leg, 0, "a cancelled move");

        // a deactivation, replaced by a move that is then left to expire and cancelled
        propose_none(env, asset);
        propose_chainlink(env, asset, ratio_feed, other_leg);
        start_cheat_block_timestamp_global(get_block_timestamp() + TIMELOCK + ROUTE_CHANGE_GRACE + 1);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);
        assert_dependents(env, leg, 1, other_leg, 0, "an expired move");
        assert!(env.oracle.chainlink_config(asset).quote_asset == leg, "the live route is untouched");

        // the leg is still held by its one dependent ...
        propose_none(env, leg);
        pass_timelock();
        assert_apply_refused_for_dependents(env, leg);

        // ... and the dependent leaves exactly once
        propose_none(env, asset);
        pass_timelock();
        apply_change(env, asset);
        assert_dependents(env, leg, 0, other_leg, 0, "an applied deactivation");
        apply_change(env, leg);
        assert!(env.oracle.route_kind(leg) == PriceRouteKind::None, "leg not deactivated");
    }

    // ------------------------------------------------------------------------------------------
    // §11.4 Composition safety
    // ------------------------------------------------------------------------------------------

    /// Repoints `asset` at a Chainlink route quoted in `quote_asset`, i.e. makes it composite.
    fn make_composite(env: Env, asset: ContractAddress, feed: ContractAddress, quote_asset: ContractAddress) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed, 3600, quote_asset));
        start_cheat_block_timestamp_global(get_block_timestamp() + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    fn test_scaled_over_non_terminal_base_is_invalid() {
        let env = setup();
        let (underlying, underlying_feed) = setup_usd_asset(env, 18, 200_000_000);
        let (usd_asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, 1_100_000_000_000_000_000);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));
        assert!(env.price_oracle.price(asset).is_valid, "price should start out valid");

        // the base asset's own route is made composite after the fact. `apply_route_change` refuses
        // that while the Scaled route stands on it ("asset-has-dependents"), so the config is written
        // straight to storage: the guarantee under test is structural
        store(
            env.oracle.contract_address,
            map_entry_address(selector!("chainlink_configs"), array![underlying.into()].span()),
            array![underlying_feed.contract_address.into(), 8, 3600, usd_asset.into()].span(),
        );
        assert!(env.oracle.chainlink_config(underlying).quote_asset == usd_asset, "fixture: base is composite");

        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a non-terminal base leg must invalidate the price");
        assert!(price.value == 0, "must not fall back to the bare ratio");
        // the underlying itself still prices, one level of composition is allowed
        assert!(env.price_oracle.price(underlying).is_valid, "one level of composition must still work");
    }

    /// The third composite kind. A `Chainlink` route is terminal or composite depending on its
    /// *config*, not its kind, so a composed feed's quote leg is non-terminal as soon as its own config
    /// carries a `quote_asset`. The manager API cannot get there: `assert_terminal_route` runs when the
    /// composite is written, and `apply_route_change` refuses to make a leg composite while a composite
    /// stands on it. The guarantee still has to be structural, for storage written around the API, and
    /// this is the Chainlink case of it.
    ///
    /// Live relevance: wstETH is a composed Chainlink route over ETH. If ETH ever carried a composed
    /// config, wstETH would stop pricing rather than compose two levels deep.
    #[test]
    fn test_chainlink_over_non_terminal_quote_is_invalid() {
        let env = setup();
        let (quote, quote_feed) = setup_usd_asset(env, 18, 300_000_000_000);
        let (usd_asset, _) = setup_usd_asset(env, 18, 100_000_000);

        // a wstETH/ETH shaped feed composed over a terminal quote asset
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 120_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, quote));
        assert!(env.price_oracle.price(asset).value == 3600 * SCALE, "price should start out composed");

        // now the quote asset itself becomes composite, one level too deep; written straight to
        // storage, since `apply_route_change` refuses it ("asset-has-dependents")
        store(
            env.oracle.contract_address,
            map_entry_address(selector!("chainlink_configs"), array![quote.into()].span()),
            array![quote_feed.contract_address.into(), 8, 3600, usd_asset.into()].span(),
        );
        assert!(env.oracle.chainlink_config(quote).quote_asset == usd_asset, "fixture: quote is composite");

        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a non-terminal quote leg must invalidate the price");
        assert!(price.value == 0, "must not fall back to the bare ratio");
        // the quote asset still prices on its own; only its use as a leg is refused
        assert!(env.price_oracle.price(quote).is_valid, "one level of composition must still work");
    }

    #[test]
    fn test_mutually_quoting_routes_terminate() {
        let env = setup();
        let (first, first_feed) = setup_usd_asset(env, 18, 200_000_000);
        let (second, second_feed) = setup_usd_asset(env, 18, 400_000_000);

        // second quotes first, which configuration allows since first is terminal
        make_composite(env, second, second_feed.contract_address, first);
        // first is then made to quote second. Configuration refuses this ("quote-asset-not-terminal"),
        // so the cycle is written straight to storage: the guarantee under test is structural, not a
        // config time check that a later change or a botched upgrade could bypass.
        store(
            env.oracle.contract_address,
            map_entry_address(selector!("chainlink_configs"), array![first.into()].span()),
            array![first_feed.contract_address.into(), 8, 3600, second.into()].span(),
        );

        // both resolve to invalid without recursing
        assert!(!env.price_oracle.price(first).is_valid, "mutual quoting must not resolve");
        assert!(!env.price_oracle.price(second).is_valid, "mutual quoting must not resolve");
        assert!(env.price_oracle.price(first).value == 0, "must not fall back to the bare ratio");
    }

    #[test]
    fn test_chainlink_non_usd_feed_composes_once() {
        let env = setup();
        // ETH/USD at $3000, and a wstETH/ETH style feed at 1.2 ETH
        let (eth, _) = setup_usd_asset(env, 18, 300_000_000_000);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 120_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, eth));

        let price = env.price_oracle.price(asset);
        assert!(price.value == 3600 * SCALE, "non-USD feed not composed with its quote asset");
        assert!(price.is_valid, "composed price should be valid");
        // as a quote leg it is not terminal
        assert!(!env.oracle.price_terminal(asset).is_valid, "a composite route is not a terminal route");
    }

    // ------------------------------------------------------------------------------------------
    // §11.5 Quote leg mandatory
    // ------------------------------------------------------------------------------------------

    #[test]
    #[should_panic(expected: "invalid-zero-base-asset")]
    fn test_scaled_route_requires_base_asset() {
        let env = setup();
        let underlying = deploy_asset_with_decimals(alice(), 18).contract_address;
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(Zero::zero(), wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    #[test]
    #[should_panic(expected: "quote-asset-not-terminal")]
    fn test_quote_asset_must_be_routed() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, contract_address_const::<'none'>()));
    }

    #[test]
    #[should_panic(expected: "self-referential-quote-asset")]
    fn test_quote_asset_cannot_be_the_asset_itself() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, asset));
    }

    #[test]
    #[should_panic(expected: "wrapper-underlying-mismatch")]
    fn test_scaled_route_checks_wrapper_underlying() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 200_000_000);
        let (other, _) = setup_usd_asset(env, 18, 200_000_000);
        let wrapper = deploy_wrapper(other, 18, SCALE);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    // ------------------------------------------------------------------------------------------
    // §11.6 Rate bounds and anchors
    // ------------------------------------------------------------------------------------------

    fn setup_scaled(env: Env, max_growth_per_second: u128) -> (ContractAddress, IMockERC4626Dispatcher) {
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, max_growth_per_second, 2 * SCALE.try_into().unwrap()));
        (asset, wrapper)
    }

    #[test]
    fn test_rate_upper_bound_boundary() {
        let env = setup();
        let growth: u128 = 1_000_000_000_000; // 1e12 [SCALE/s]
        let (asset, wrapper) = setup_scaled(env, growth);

        let elapsed: u128 = 1000;
        start_cheat_block_timestamp_global(START_TIME + elapsed.try_into().unwrap());

        // exactly on the cone
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + growth * elapsed).into());
        assert!(env.price_oracle.price(asset).is_valid, "rate on the upper bound must be valid");

        // one wei above it
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + growth * elapsed + 1).into());
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "rate above the upper bound must be invalid");
        // as with a stale feed, the value is still surfaced; only the flag decides
        assert!(price.value != 0, "the observed value is still reported");
    }

    #[test]
    fn test_rate_lower_bound_boundary() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        // exactly at min_rate_ratio (0.99) of the anchor
        wrapper.set_assets_per_share(990_000_000_000_000_000);
        assert!(env.price_oracle.price(asset).is_valid, "rate on the lower bound must be valid");

        // just below it
        wrapper.set_assets_per_share(989_999_999_999_999_999);
        assert!(!env.price_oracle.price(asset).is_valid, "rate below the lower bound must be invalid");

        // a one wei dip below parity is tolerated: a hard parity floor would freeze the market
        wrapper.set_assets_per_share(SCALE - 1);
        assert!(env.price_oracle.price(asset).is_valid, "a one wei dip below parity must not invalidate");
    }

    #[test]
    fn test_rate_max_rate_caps_the_cone() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        // far enough in the future that the cone would allow anything
        start_cheat_block_timestamp_global(START_TIME + 10_000_000);
        wrapper.set_assets_per_share(2 * SCALE);
        assert!(env.price_oracle.price(asset).is_valid, "rate at max_rate must be valid");

        wrapper.set_assets_per_share(2 * SCALE + 1);
        assert!(!env.price_oracle.price(asset).is_valid, "rate above max_rate must be invalid");
    }

    fn setup_scaled_with_headroom(
        env: Env, max_growth_per_second: u128, anchor_headroom: u128,
    ) -> (ContractAddress, IMockERC4626Dispatcher) {
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let asset = wrapper.contract_address;
        add_scaled(
            env,
            asset,
            ScaledConfig {
                anchor_headroom,
                ..scaled_config(underlying, asset, max_growth_per_second, 2 * SCALE.try_into().unwrap()),
            },
        );
        (asset, wrapper)
    }

    /// A wrapper credits yield in discrete steps, not continuously. Without headroom the first credit
    /// after an anchor sits above a ceiling that has had no time to grow, and the asset is invalid until
    /// the slope catches up (about six hours for a day of xSTRK yield at 1e10/s). The headroom admits it.
    #[test]
    fn test_anchor_headroom_admits_a_discrete_credit_right_after_the_anchor() {
        let env = setup();
        let growth: u128 = 10_000_000_000; // config.ts maxGrowthPerSecond
        let headroom: u128 = 1_000_000_000_000_000; // config.ts anchorHeadroom, 0.1%
        let (asset, wrapper) = setup_scaled_with_headroom(env, growth, headroom);

        // one day of xSTRK yield (6.86%/yr -> 0.0188%), credited one hour after the anchor
        let step: u128 = 188_000_000_000_000;
        start_cheat_block_timestamp_global(START_TIME + 3600);
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + step).into());
        assert!(env.price_oracle.price(asset).is_valid, "a credit inside the headroom must be valid");

        // the ceiling is anchor + headroom + slope x elapsed
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + headroom + growth * 3600).into());
        assert!(env.price_oracle.price(asset).is_valid, "rate on the raised ceiling must be valid");
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + headroom + growth * 3600 + 1).into());
        assert!(!env.price_oracle.price(asset).is_valid, "rate above the raised ceiling must be invalid");
    }

    /// The same credit with no headroom is out of the cone, which is the behaviour the headroom fixes.
    #[test]
    fn test_without_headroom_a_discrete_credit_right_after_the_anchor_is_invalid() {
        let env = setup();
        let (asset, wrapper) = setup_scaled_with_headroom(env, 10_000_000_000, 0);
        start_cheat_block_timestamp_global(START_TIME + 3600);
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + 188_000_000_000_000_u128).into());
        assert!(!env.price_oracle.price(asset).is_valid, "fixture: no headroom, the credit is out of the cone");
        start_cheat_block_timestamp_global(START_TIME + 18_800);
        assert!(env.price_oracle.price(asset).is_valid, "the slope admits it 5.2h after the anchor");
    }

    #[test]
    fn test_anchor_headroom_is_still_capped_by_max_rate() {
        let env = setup();
        let (asset, wrapper) = setup_scaled_with_headroom(env, 1_000_000_000_000, MAX_ANCHOR_HEADROOM);
        start_cheat_block_timestamp_global(START_TIME + 10_000_000);
        wrapper.set_assets_per_share(2 * SCALE);
        assert!(env.price_oracle.price(asset).is_valid, "rate at max_rate must be valid");
        wrapper.set_assets_per_share(2 * SCALE + 1);
        assert!(!env.price_oracle.price(asset).is_valid, "rate above max_rate must be invalid");
    }

    #[test]
    #[should_panic(expected: "invalid-anchor-headroom")]
    fn test_scaled_route_rejects_an_anchor_headroom_above_the_bound() {
        let env = setup();
        setup_scaled_with_headroom(env, 1_000_000_000_000, MAX_ANCHOR_HEADROOM + 1);
    }

    /// The anchor refresh is manager only. It is not permissionless because each refresh restates
    /// the floor as `ref_rate * min_rate_ratio`: repeated refreshes walk the floor down
    /// multiplicatively, and there is no `min_rate` to stop that the way `max_rate` caps the ceiling.
    #[test]
    fn test_reanchor_tightens_the_bound() {
        let env = setup();
        let growth: u128 = 1_000_000_000_000;
        let (asset, wrapper) = setup_scaled(env, growth);

        start_cheat_block_timestamp_global(START_TIME + 1000);
        let rate: u256 = (SCALE.try_into().unwrap() + growth * 500).into();
        wrapper.set_assets_per_share(rate);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);

        let config = env.oracle.scaled_config(asset);
        assert!(config.ref_rate.into() == rate, "anchor not refreshed");
        assert!(config.ref_timestamp == START_TIME + 1000, "anchor timestamp not refreshed");

        // the cone now starts from the new anchor: a rate the old cone allowed is out of bounds
        wrapper.set_assets_per_share((SCALE.try_into().unwrap() + growth * 1000).into());
        assert!(!env.price_oracle.price(asset).is_valid, "the refreshed anchor must tighten the ceiling");
        wrapper.set_assets_per_share(config.ref_rate.into());
        assert!(env.price_oracle.price(asset).is_valid, "the anchor itself is within bounds");
    }

    /// The floor is a real bound only while re-anchoring is reviewed: five 1% steps walk it below a
    /// 5% loss that the cone rejects outright in one step. This is what the manager gate buys.
    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_anchor_refresh_cannot_be_walked_down_by_anyone() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        // a 5% loss is out of bounds in one step
        wrapper.set_assets_per_share(950_000_000_000_000_000);
        assert!(!env.price_oracle.price(asset).is_valid, "5% drop should be invalid");

        // and the 1% step that would start walking the floor down is not available to alice
        wrapper.set_assets_per_share(990_000_000_000_000_000);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);
    }

    #[test]
    fn test_reanchor_takes_the_wrapper_rate() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        // a rate the cone rejects; only the manager can re-accept it, and only as reported
        wrapper.set_assets_per_share(1_500_000_000_000_000_000);
        assert!(!env.price_oracle.price(asset).is_valid, "rate should be out of bounds");

        start_cheat_block_timestamp_global(START_TIME + 60);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);

        let config = env.oracle.scaled_config(asset);
        assert!(config.ref_rate == 1_500_000_000_000_000_000, "anchor must be the wrapper reported rate");
        assert!(env.price_oracle.price(asset).is_valid, "price valid again after re-anchoring");
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_reanchor_is_manager_only() {
        let env = setup();
        let (asset, _) = setup_scaled(env, 1_000_000_000_000);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);
    }

    #[test]
    #[should_panic(expected: "anchor-rate-below-parity")]
    fn test_scaled_route_rejects_anchor_below_parity() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE - 1);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    // ------------------------------------------------------------------------------------------
    // Configuration validation. Every write-time guardrail, because these are what keep a source
    // that cannot be made safe on the read path out of a route in the first place (§3.4, §3.5).
    // ------------------------------------------------------------------------------------------

    fn deploy_wide_token(decimals: u8) -> ContractAddress {
        deploy_with_args("MockWideDecimalsToken", array![decimals.into()])
    }

    #[test]
    #[should_panic(expected: "invalid-zero-asset")]
    fn test_listing_rejects_a_zero_asset() {
        let env = setup();
        let feed = deploy_feed(8, 100_000_000);
        add_chainlink(env, Zero::zero(), chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "invalid-zero-feed")]
    fn test_chainlink_route_requires_a_feed() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        add_chainlink(env, asset, chainlink_config(Zero::zero(), 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "invalid-zero-wrapper")]
    fn test_scaled_route_requires_a_wrapper() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        add_scaled(
            env, asset, scaled_config(underlying, Zero::zero(), 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    #[test]
    #[should_panic(expected: "self-referential-base-asset")]
    fn test_scaled_route_rejects_a_self_referential_base_asset() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(asset, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));
    }

    #[test]
    #[should_panic(expected: "invalid-min-rate-ratio")]
    fn test_scaled_route_rejects_a_zero_min_rate_ratio() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let mut config = scaled_config(
            underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap(),
        );
        config.min_rate_ratio = 0;
        add_scaled(env, wrapper.contract_address, config);
    }

    /// A ratio above SCALE would put the floor above the anchor, so the route would be invalid from
    /// the moment it is listed.
    #[test]
    #[should_panic(expected: "invalid-min-rate-ratio")]
    fn test_scaled_route_rejects_a_min_rate_ratio_above_parity() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let mut config = scaled_config(
            underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap(),
        );
        config.min_rate_ratio = SCALE.try_into().unwrap() + 1;
        add_scaled(env, wrapper.contract_address, config);
    }

    #[test]
    #[should_panic(expected: "share-decimals-out-of-range")]
    fn test_scaled_route_rejects_wide_share_decimals() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 100, SCALE);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    #[test]
    #[should_panic(expected: "underlying-decimals-out-of-range")]
    fn test_scaled_route_rejects_wide_underlying_decimals() {
        let env = setup();
        let underlying = deploy_wide_token(100);
        let feed = deploy_feed(8, 100_000_000);
        add_chainlink(env, underlying, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    /// The constructor's own message is wrapped by the deployment failure, so these three assert on
    /// the failure rather than on the text. `setup()` is the positive control: it deploys the same
    /// contract with all three arguments non-zero in every other test in this file.
    #[test]
    #[should_panic]
    fn test_constructor_rejects_a_zero_manager() {
        let pragma = deploy_contract("MockPragmaOracle");
        deploy_with_args("OracleV2", array![owner().into(), Zero::zero(), pragma.into(), TIMELOCK.into()]);
    }

    // ------------------------------------------------------------------------------------------
    // §8 Legacy Pragma kind. It reproduces `oracle.cairo`'s semantics with isolated reads, so each
    // of that contract's validity rules has to hold here too — and fail closed rather than revert.
    // ------------------------------------------------------------------------------------------

    fn pragma_config_with(timeout: u64, number_of_sources: u32) -> OracleConfig {
        OracleConfig {
            pragma_key: PRAGMA_KEY,
            timeout,
            number_of_sources,
            start_time_offset: 0,
            time_window: 0,
            aggregation_mode: AggregationMode::Median,
        }
    }

    fn setup_pragma_asset(env: Env, config: OracleConfig) -> ContractAddress {
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        env.pragma.set_price(PRAGMA_KEY, 2 * SCALE.try_into().unwrap());
        add_pragma(env, asset, config);
        asset
    }

    #[test]
    fn test_pragma_staleness_is_enforced_and_can_be_disabled() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        assert!(env.price_oracle.price(asset).is_valid, "price not set up");

        env.pragma.set_last_updated_timestamp(PRAGMA_KEY, START_TIME - 3600);
        assert!(env.price_oracle.price(asset).is_valid, "exactly at the timeout must still be valid");
        env.pragma.set_last_updated_timestamp(PRAGMA_KEY, START_TIME - 3601);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "past the timeout must be invalid");
        // as elsewhere, the observed value is still surfaced; only the flag decides
        assert!(price.value == 2 * SCALE, "the stale value is still reported");

        // a zero timeout disables the check
        let fresh = setup_pragma_asset(env, pragma_config_with(0, 2));
        env.pragma.set_last_updated_timestamp(PRAGMA_KEY, 1);
        assert!(env.price_oracle.price(fresh).is_valid, "a zero timeout must disable the staleness check");
    }

    #[test]
    fn test_pragma_future_updated_at_is_clamped() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        env.pragma.set_last_updated_timestamp(PRAGMA_KEY, START_TIME + 10_000);
        assert!(env.price_oracle.price(asset).is_valid, "a future timestamp must clamp to a zero delta");
    }

    #[test]
    fn test_pragma_source_count_is_enforced() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 5));

        env.pragma.set_num_sources_aggregated(PRAGMA_KEY, 5);
        assert!(env.price_oracle.price(asset).is_valid, "exactly the required sources must be valid");
        env.pragma.set_num_sources_aggregated(PRAGMA_KEY, 4);
        assert!(!env.price_oracle.price(asset).is_valid, "too few sources must be invalid");
    }

    #[test]
    fn test_pragma_zero_price_is_invalid() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        env.pragma.set_price(PRAGMA_KEY, 0);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid && price.value == 0, "a zero Pragma price must be invalid");
    }

    /// The legacy reads are syscall-isolated too, so a Pragma oracle that does not answer `get_data`
    /// degrades rather than reverting — which is the one behavioural difference from `oracle.cairo`
    /// that matters for liveness.
    #[test]
    fn test_absent_pragma_oracle_is_invalid_not_reverting() {
        start_cheat_block_timestamp_global(START_TIME);
        let not_a_pragma = deploy_contract("MockMalformedFeed");
        let address = deploy_with_args(
            "OracleV2", array![owner().into(), manager().into(), not_a_pragma.into(), TIMELOCK.into()],
        );
        let oracle = IOracleV2Dispatcher { contract_address: address };
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        cheat_caller_address(address, manager(), CheatSpan::TargetCalls(1));
        oracle.add_pragma_asset(asset, pragma_config_with(3600, 2));

        let price = IOracleDispatcher { contract_address: address }.price(asset);
        assert!(!price.is_valid && price.value == 0, "a source without the entrypoint must be invalid");
    }

    // ------------------------------------------------------------------------------------------
    // §6.6 Reference deviation: an independent Pragma price watched against the routed one. A
    // monitoring view only, so nothing about the reference may change what `price()` returns.
    // ------------------------------------------------------------------------------------------

    const REFERENCE_KEY: felt252 = 'REF/USD';

    fn reference_config(timeout: u64) -> OracleConfig {
        OracleConfig { pragma_key: REFERENCE_KEY, ..pragma_config_with(timeout, 2) }
    }

    fn set_reference(env: Env, asset: ContractAddress, config: OracleConfig) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_reference_pragma_config(asset, config);
    }

    #[test]
    fn test_reference_deviation_measures_the_gap_to_the_routed_price() {
        let env = setup();
        // routed: Chainlink at 3000.00000000; reference: Pragma 1% above
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        env.pragma.set_price(REFERENCE_KEY, 3030 * SCALE.try_into().unwrap());
        set_reference(env, asset, reference_config(3600));

        assert!(env.oracle.reference_price(asset).value == 3030 * SCALE, "reference not read from Pragma");
        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid, "deviation should be valid while both prices are");
        assert!(deviation == PERCENT, "a 30 gap on 3000 is 1%");

        // a reference below the routed price is the divisor: the gap is measured on the smaller price
        env.pragma.set_price(REFERENCE_KEY, 2970 * SCALE.try_into().unwrap());
        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid && deviation == SCALE / 99, "a 30 gap on 2970 is 1/99, rounded down");

        // and the same two prices the other way round measure the same
        let (swapped, _) = setup_usd_asset(env, 18, 297_000_000_000);
        env.pragma.set_price(REFERENCE_KEY, 3000 * SCALE.try_into().unwrap());
        set_reference(env, swapped, reference_config(3600));
        let (deviation, is_valid) = env.oracle.reference_deviation(swapped);
        assert!(is_valid && deviation == SCALE / 99, "deviation must not depend on which price is higher");
    }

    /// The comparison is against what the pools read, so for a composite route it is the composed
    /// price, not one of its legs.
    #[test]
    fn test_reference_deviation_uses_the_composed_price() {
        let env = setup();
        // underlying at $2, wrapper worth 1.1 underlying: the pools read $2.20
        let (underlying, _) = setup_usd_asset(env, 18, 200_000_000);
        let wrapper = deploy_wrapper(underlying, 18, 1_100_000_000_000_000_000);
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));
        env.pragma.set_price(REFERENCE_KEY, (2 * SCALE * 11 / 10).try_into().unwrap());
        set_reference(env, asset, reference_config(3600));

        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid && deviation == 0, "a reference matching the composed price deviates by zero");
    }

    #[test]
    fn test_reference_never_changes_the_routed_price() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        let before = env.price_oracle.price(asset);

        // a wildly divergent reference must neither move nor invalidate the routed price
        env.pragma.set_price(REFERENCE_KEY, SCALE.try_into().unwrap());
        set_reference(env, asset, reference_config(3600));
        let (deviation, _) = env.oracle.reference_deviation(asset);
        assert!(deviation == 2999 * SCALE, "fixture should diverge widely: a 2999 gap on a reference of 1");
        let after = env.price_oracle.price(asset);
        assert!(after.value == before.value && after.is_valid, "a divergent reference must not move the price");

        // nor must a dead one
        env.pragma.set_price(REFERENCE_KEY, 0);
        let after = env.price_oracle.price(asset);
        assert!(after.value == before.value && after.is_valid, "an invalid reference must not invalidate the price");
    }

    #[test]
    fn test_reference_deviation_needs_both_prices() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 300_000_000_000);

        let (_, is_valid) = env.oracle.reference_deviation(asset);
        assert!(!is_valid, "no deviation without a reference");
        assert!(!env.oracle.reference_price(asset).is_valid, "an unset reference must price invalid");

        env.pragma.set_price(REFERENCE_KEY, 3000 * SCALE.try_into().unwrap());
        set_reference(env, asset, reference_config(3600));
        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid && deviation == 0, "matching sources deviate by zero");

        // a stale reference
        env.pragma.set_last_updated_timestamp(REFERENCE_KEY, START_TIME - 3601);
        let (_, is_valid) = env.oracle.reference_deviation(asset);
        assert!(!is_valid, "a stale reference must not report a deviation");

        // a stale routed price, with the reference fresh again (the mock reports "now" for 0)
        env.pragma.set_last_updated_timestamp(REFERENCE_KEY, 0);
        feed.set_updated_at(START_TIME);
        start_cheat_block_timestamp_global(START_TIME + 3601);
        assert!(env.oracle.reference_price(asset).is_valid, "reference should be fresh");
        let (_, is_valid) = env.oracle.reference_deviation(asset);
        assert!(!is_valid, "a stale routed price must not report a deviation");
    }

    #[test]
    fn test_reference_config_is_immediate_and_clearable() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        env.pragma.set_price(REFERENCE_KEY, 3000 * SCALE.try_into().unwrap());

        let config = reference_config(3600);
        let mut spy = spy_events();
        set_reference(env, asset, config);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetReferencePragmaConfig(OracleV2::SetReferencePragmaConfig { asset, config }),
                    ),
                ],
            );
        // live at once, and no route change was staged or applied
        assert!(env.oracle.reference_pragma_config(asset) == config, "reference config not stored");
        assert!(env.oracle.reference_price(asset).is_valid, "reference should be live without a timelock");
        let (is_pending, _, _) = env.oracle.pending_route_change(asset);
        assert!(!is_pending, "setting a reference must not stage a route change");
        assert!(env.oracle.route_kind(asset) == PriceRouteKind::Chainlink, "the route must be untouched");

        // a zero key clears it
        set_reference(env, asset, OracleConfig { pragma_key: 0, ..config });
        assert!(env.oracle.reference_pragma_config(asset).pragma_key == 0, "reference not cleared");
        assert!(!env.oracle.reference_price(asset).is_valid, "a cleared reference must price invalid");
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_reference_config_is_manager_only() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.set_reference_pragma_config(asset, reference_config(3600));
    }

    #[test]
    #[should_panic(expected: "pragma-twap-not-supported")]
    fn test_reference_config_rejects_a_twap() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        set_reference(
            env, asset, OracleConfig { start_time_offset: 3600, time_window: 1800, ..reference_config(3600) },
        );
    }

    /// A reference that cannot go stale would keep measuring after its publishers stopped and hold
    /// guarded actions indefinitely as the routed price drifts away from the frozen value.
    #[test]
    #[should_panic(expected: "reference-timeout-must-be-set")]
    fn test_reference_config_rejects_a_zero_timeout() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        set_reference(env, asset, reference_config(0));
    }

    #[test]
    #[should_panic(expected: "reference-sources-must-be-set")]
    fn test_reference_config_rejects_a_zero_source_floor() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 300_000_000_000);
        set_reference(env, asset, OracleConfig { number_of_sources: 0, ..reference_config(3600) });
    }

    /// A raw answer that floors to zero once normalised (1 at 30 decimals, within `MAX_DECIMALS`) is
    /// fresh and sufficiently sourced, but a zero price must not be valid: a debt priced at zero
    /// would borrow against nothing.
    #[test]
    fn test_pragma_price_normalising_to_zero_is_invalid() {
        start_cheat_block_timestamp_global(START_TIME);
        let pragma = deploy_with_args("MockWideDecimalsPragma", array![30]);
        let address = deploy_with_args(
            "OracleV2", array![owner().into(), manager().into(), pragma.into(), TIMELOCK.into()],
        );
        let oracle = IOracleV2Dispatcher { contract_address: address };
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        cheat_caller_address(address, manager(), CheatSpan::TargetCalls(1));
        oracle.add_pragma_asset(asset, pragma_config_with(3600, 2));

        let price = IOracleDispatcher { contract_address: address }.price(asset);
        assert!(price.value == 0 && !price.is_valid, "a price that normalises to zero must be invalid");
    }

    // ------------------------------------------------------------------------------------------
    // §11.7 Failure isolation
    // ------------------------------------------------------------------------------------------

    /// Two legs answering near u128::MAX (8 decimals) multiply to about 1e79 in `compose`. A panicking
    /// `u256_mul_div` there would revert `price()`, and with it every pool interaction on the pair.
    #[test]
    fn test_composite_overflow_is_invalid_not_reverting() {
        let env = setup();
        let max: u128 = 340282366920938463463374607431768211455;
        let (quote, _) = setup_usd_asset(env, 18, max);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, max);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, quote));
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid && price.value == 0, "an unrepresentable composite price must be invalid");

        // a ratio two orders of magnitude lower brings the product under 2^256: representable, so valid
        feed.set_answer(1_000_000_000_000_000_000_000_000_000_000_000_000); // 1e36
        assert!(env.price_oracle.price(asset).is_valid, "a representable composite price must be valid");
    }

    /// A wrapper answering an absurd rate is outside the cone and must be invalid, not a revert, both
    /// when `rate x base` does not fit a u256 and when the rate itself does not (base $100k, 8 decimals).
    #[test]
    fn test_scaled_overflow_is_invalid_not_reverting() {
        let env = setup();
        let (base, _) = setup_usd_asset(env, 8, 10_000_000_000_000); // $100,000
        let wrapper = deploy_wrapper(base, 8, 100_000_000); // rate 1.0
        let asset = wrapper.contract_address;
        add_scaled(env, asset, scaled_config(base, asset, 10_000_000_000, 2 * SCALE.try_into().unwrap()));
        assert!(env.price_oracle.price(asset).is_valid, "fixture: valid at listing");

        wrapper
            .set_assets_per_share(
                1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ); // 1e66: the composed value overflows
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid && price.value == 0, "an unrepresentable composed price must be invalid");

        wrapper
            .set_assets_per_share(
                100_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ); // 1e68: the normalised rate itself overflows
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid && price.value == 0, "an unrepresentable rate must be invalid");
        let (rate, in_bounds) = env.oracle.conversion_rate(asset);
        assert!(rate == 0 && !in_bounds, "the monitoring view must report it the same way");
    }

    #[test]
    fn test_panicking_feed_is_invalid_not_reverting() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);

        feed.set_should_panic(true);
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a panicking source must be reported invalid");
        assert!(price.value == 0, "a panicking source must not report a value");
    }

    #[test]
    fn test_panicking_wrapper_is_invalid_not_reverting() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        wrapper.set_should_panic(true);
        assert!(!env.price_oracle.price(asset).is_valid, "a panicking wrapper must be reported invalid");
        let (rate, is_valid) = env.oracle.conversion_rate(asset);
        assert!(rate == 0 && !is_valid, "conversion rate view must degrade too");
    }

    #[test]
    fn test_malformed_response_is_invalid_not_reverting() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_contract("MockMalformedFeed");
        add_chainlink(env, asset, chainlink_config(feed, 3600, Zero::zero()));

        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a non-deserializable response must be reported invalid");
        assert!(price.value == 0, "a non-deserializable response must not report a value");
    }

    #[test]
    fn test_wrong_contract_at_the_feed_address_is_invalid_not_reverting() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);

        // repoint the feed at a contract that does not implement the aggregator entrypoint;
        // written directly to storage because configuration would reject it
        store(
            env.oracle.contract_address,
            map_entry_address(selector!("chainlink_configs"), array![asset.into()].span()),
            array![env.pragma.contract_address.into(), 8, 3600, 0].span(),
        );

        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid, "a source without the entrypoint must be reported invalid");
        assert!(price.value == 0, "a source without the entrypoint must not report a value");
    }

    fn interest_rate_config() -> InterestRateConfig {
        InterestRateConfig {
            min_target_utilization: 75_000,
            max_target_utilization: 99_999,
            target_utilization: 87_500,
            min_full_utilization_rate: 1582470460,
            max_full_utilization_rate: 32150205761,
            zero_utilization_rate: 158247046,
            rate_half_life: 172_800,
            target_rate_percent: 20 * PERCENT,
        }
    }

    fn asset_params(asset: ContractAddress) -> AssetParams {
        AssetParams {
            asset,
            floor: SCALE / 10_000,
            initial_full_utilization_rate: (1582470460 + 32150205761) / 2,
            max_utilization: SCALE,
            is_legacy: false,
            fee_rate: 0,
        }
    }

    #[test]
    #[should_panic(expected: "oracle-price-invalid")]
    fn test_failure_surfaces_as_the_pools_own_assertion() {
        let env = setup();
        let (asset, feed) = setup_usd_asset(env, 18, 100_000_000);
        let curator = contract_address_const::<'curator'>();
        let pool = IPoolDispatcher {
            contract_address: deploy_with_args(
                "Pool", array!['PoolName', owner().into(), curator.into(), env.oracle.contract_address.into()],
            ),
        };

        feed.set_should_panic(true);
        // the source's panic does not propagate: the pool rejects the listing with its own error
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(asset), interest_rate_config());
    }

    #[test]
    fn test_pool_views_do_not_revert_on_a_broken_source() {
        let env = setup();
        let (collateral, collateral_feed) = setup_usd_asset(env, 18, 100_000_000);
        let (debt, _) = setup_usd_asset(env, 18, 100_000_000);
        let curator = contract_address_const::<'curator'>();
        let pool = IPoolDispatcher {
            contract_address: deploy_with_args(
                "Pool", array!['PoolName', owner().into(), curator.into(), env.oracle.contract_address.into()],
            ),
        };

        let collateral_asset = IERC20Dispatcher { contract_address: collateral };
        let debt_asset = IERC20Dispatcher { contract_address: debt };
        cheat_caller_address(collateral, alice(), CheatSpan::TargetCalls(1));
        collateral_asset.approve(pool.contract_address, SCALE);
        cheat_caller_address(debt, alice(), CheatSpan::TargetCalls(1));
        debt_asset.approve(pool.contract_address, SCALE);
        cheat_caller_address(collateral, alice(), CheatSpan::TargetCalls(1));
        collateral_asset.transfer(curator, SCALE);
        cheat_caller_address(debt, alice(), CheatSpan::TargetCalls(1));
        debt_asset.transfer(curator, SCALE);
        cheat_caller_address(collateral, curator, CheatSpan::TargetCalls(1));
        collateral_asset.approve(pool.contract_address, SCALE);
        cheat_caller_address(debt, curator, CheatSpan::TargetCalls(1));
        debt_asset.approve(pool.contract_address, SCALE);

        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(collateral), interest_rate_config());
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(debt), interest_rate_config());
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .set_pair_config(
                collateral,
                debt,
                PairConfig { max_ltv: (80 * PERCENT).try_into().unwrap(), liquidation_factor: 0, debt_cap: 0 },
            );

        collateral_feed.set_should_panic(true);

        // documented behaviour of check_collateralization: it returns rather than reverting when a
        // price is invalid, which only holds because the router swallowed the source's panic
        let (_, collateral_value, debt_value) = pool.check_collateralization(collateral, debt, alice());
        assert!(collateral_value == 0 && debt_value == 0, "no values should be derived from a broken source");
        assert!(!pool.price(collateral).is_valid, "the pool must see the price as invalid");
        assert!(pool.price(debt).is_valid, "the unaffected asset must still price");
    }

    // ------------------------------------------------------------------------------------------
    // Remaining read-path branches
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_scaled_zero_rate_is_invalid() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);
        wrapper.set_assets_per_share(0);
        let (rate, is_valid) = env.oracle.conversion_rate(asset);
        assert!(!is_valid && rate == 0, "a zero conversion rate must be out of bounds");
        assert!(!env.price_oracle.price(asset).is_valid, "a zero conversion rate must not price");
    }

    /// The cone is evaluated arithmetically from `ref_timestamp`, so a block timestamp behind the
    /// anchor must clamp `elapsed` to zero rather than underflow.
    #[test]
    fn test_rate_bounds_clamp_elapsed_behind_the_anchor() {
        let env = setup();
        let growth: u128 = 1_000_000_000_000;
        let (asset, wrapper) = setup_scaled(env, growth);

        start_cheat_block_timestamp_global(START_TIME - 1000);
        // no growth is allowed for negative elapsed: the anchor itself is the ceiling
        wrapper.set_assets_per_share(SCALE);
        assert!(env.price_oracle.price(asset).is_valid, "the anchor itself must stay valid");
        wrapper.set_assets_per_share(SCALE + 1);
        assert!(!env.price_oracle.price(asset).is_valid, "elapsed must clamp to zero, not run backwards");
    }

    /// The monitoring views are route-kind specific and must report "not applicable" rather than
    /// silently answering for the wrong kind of route.
    #[test]
    fn test_monitoring_views_are_route_kind_gated() {
        let env = setup();
        let (chainlink_asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let pragma_asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        let unrouted = deploy_asset_with_decimals(alice(), 18).contract_address;

        for asset in array![chainlink_asset, pragma_asset, unrouted] {
            let (rate, is_valid) = env.oracle.conversion_rate(asset);
            assert!(!is_valid && rate == 0, "conversion_rate must only answer for a Scaled route");
        }
    }

    #[test]
    fn test_configuration_getters_round_trip() {
        let env = setup();
        assert!(env.oracle.pragma_oracle() == env.pragma.contract_address, "pragma oracle not exposed");
        assert!(env.oracle.route_timelock() == TIMELOCK, "timelock not exposed");
        assert!(env.oracle.upgrade_name() == 'Vesu Oracle V2', "upgrade name not exposed");

        let (chainlink_asset, feed) = setup_usd_asset(env, 18, 100_000_000);
        let config = env.oracle.chainlink_config(chainlink_asset);
        assert!(config.feed == feed.contract_address, "feed not stored");
        assert!(config.max_staleness == 3600, "staleness bound not stored");
        // decimals are derived, not taken from the caller's input
        assert!(config.feed_decimals == 8, "decimals not derived");

        let pragma_asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        assert!(env.oracle.pragma_config(pragma_asset).pragma_key == PRAGMA_KEY, "pragma key not stored");

        let scaled = env.oracle.scaled_config(chainlink_asset);
        assert!(scaled.wrapper == Zero::zero(), "an unrelated kind's config must stay empty");
    }

    // ------------------------------------------------------------------------------------------
    // §11.9 Access control
    // ------------------------------------------------------------------------------------------

    #[test]
    #[should_panic(expected: "route-already-set")]
    fn test_listing_is_only_for_unrouted_assets() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_listing_is_manager_only() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.add_chainlink_asset(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_proposing_is_manager_only() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "route-not-set")]
    fn test_proposing_requires_an_existing_route() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "route-change-timelocked")]
    fn test_route_change_is_timelocked() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        let (is_pending, kind, eta) = env.oracle.pending_route_change(asset);
        assert!(is_pending, "pending change not recorded");
        assert!(kind == PriceRouteKind::Chainlink, "pending kind not recorded");
        assert!(eta == START_TIME + TIMELOCK, "eta not recorded");

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK - 1);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    fn test_route_change_applies_after_the_timelock() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        assert!(env.price_oracle.price(asset).value == SCALE, "price not set up");

        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        // the live route is untouched until the change is applied
        assert!(env.price_oracle.price(asset).value == SCALE, "route changed before the timelock elapsed");

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        assert!(env.price_oracle.price(asset).value == 2 * SCALE, "route not changed");
        let (is_pending, kind, eta) = env.oracle.pending_route_change(asset);
        assert!(!is_pending && kind == PriceRouteKind::None && eta == 0, "pending change not cleared");
        // the staged config is zeroed too, so raw storage cannot be misread as a live proposal
        assert!(env.oracle.chainlink_config(asset).feed != Zero::zero(), "the live config must survive");
    }

    #[test]
    #[should_panic(expected: "no-pending-route-change")]
    fn test_cancelled_route_change_cannot_be_applied() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    /// The timelock is a notice period. A proposal that is not applied within the grace window after
    /// its ETA expires, so a change left pending for months cannot land without a fresh notice.
    #[test]
    #[should_panic(expected: "route-change-expired")]
    fn test_route_change_expires_after_the_grace_window() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK + ROUTE_CHANGE_GRACE + 1);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    fn test_route_change_applies_at_the_end_of_the_grace_window() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK + ROUTE_CHANGE_GRACE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        assert!(env.price_oracle.price(asset).value == 2 * SCALE, "route not changed");
    }

    /// An expired proposal can still be cancelled, and a fresh proposal restarts the clock.
    #[test]
    fn test_an_expired_route_change_can_be_cancelled_and_reproposed() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        let late = START_TIME + TIMELOCK + ROUTE_CHANGE_GRACE + 1;
        start_cheat_block_timestamp_global(late);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        let (is_pending, _, eta) = env.oracle.pending_route_change(asset);
        assert!(is_pending && eta == late + TIMELOCK, "a fresh proposal must restart the timelock");

        start_cheat_block_timestamp_global(late + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        assert!(env.price_oracle.price(asset).value == 2 * SCALE, "route not changed");
    }

    /// The quote leg is checked when a change is proposed and again when it is applied: a quote asset
    /// repointed to a composite route in between fails loudly instead of landing a route that can only
    /// price invalid.
    #[test]
    #[should_panic(expected: "quote-asset-not-terminal")]
    fn test_apply_rechecks_that_the_quote_leg_is_still_terminal() {
        let env = setup();
        let (eth, _) = setup_usd_asset(env, 18, 300_000_000_000);
        let (usdc, _) = setup_usd_asset(env, 6, 100_000_000);
        let (wsteth, _) = setup_usd_asset(env, 18, 350_000_000_000);

        // wstETH is to compose over ETH, which is terminal when proposed ...
        let ratio_feed = deploy_feed(18, 1_150_000_000_000_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(wsteth, chainlink_config(ratio_feed.contract_address, 3600, eth));
        // ... while ETH is independently repointed to compose over USDC
        let eth_usdc_feed = deploy_feed(8, 300_000_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(eth, chainlink_config(eth_usdc_feed.contract_address, 3600, usdc));

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(eth);
        assert!(env.oracle.chainlink_config(eth).quote_asset == usdc, "fixture: ETH is now a composite route");

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(wsteth);
    }

    /// The same re-check guards a Scaled route's base leg. The asset is listed on a USD feed first, so
    /// that its Scaled route is only pending while the base leg changes: a live Scaled route would
    /// hold the base leg terminal instead ("asset-has-dependents").
    #[test]
    #[should_panic(expected: "quote-asset-not-terminal")]
    fn test_apply_rechecks_that_the_base_leg_is_still_terminal() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let asset = deploy_wrapper(underlying, 18, SCALE).contract_address;
        add_chainlink(env, asset, chainlink_config(deploy_feed(8, 100_000_000).contract_address, 3600, Zero::zero()));
        let (usdc, _) = setup_usd_asset(env, 6, 100_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                asset, scaled_config(underlying, asset, 2_000_000_000_000, 3 * SCALE.try_into().unwrap()),
            );
        let feed = deploy_feed(8, 100_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(underlying, chainlink_config(feed.contract_address, 3600, usdc));

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(underlying);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    fn test_scaled_route_change_re_anchors_on_application() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);
        let underlying = env.oracle.scaled_config(asset).base_asset;

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                asset, scaled_config(underlying, asset, 2_000_000_000_000, 3 * SCALE.try_into().unwrap()),
            );

        // the rate accrues while the change sits in the timelock
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        wrapper.set_assets_per_share(1_100_000_000_000_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        let config = env.oracle.scaled_config(asset);
        assert!(config.ref_rate == 1_100_000_000_000_000_000, "anchor not refreshed on application");
        assert!(config.ref_timestamp == START_TIME + TIMELOCK, "anchor timestamp not refreshed");
        assert!(config.max_growth_per_second == 2_000_000_000_000, "new bounds not applied");
        assert!(env.price_oracle.price(asset).is_valid, "price should be valid after the change");
    }

    // ------------------------------------------------------------------------------------------
    // Decimals bounds: every `pow_10` argument on the price path is source reported, and `10^n`
    // overflows u256 well inside the range a `u8` or `u32` can carry. An overflow there is a panic
    // inside `price()`, which freezes borrow, repay, withdraw and liquidation on every pair listing
    // the asset — the failure the non-reverting design exists to prevent.
    // ------------------------------------------------------------------------------------------

    #[test]
    #[should_panic(expected: "feed-decimals-out-of-range")]
    fn test_feed_decimals_out_of_range_rejected_at_config_time() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(100, 1);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    fn test_pragma_response_decimals_out_of_range_is_invalid_not_reverting() {
        // the one exponent no configuration-time check can bound: it arrives with the response
        start_cheat_block_timestamp_global(START_TIME);
        let pragma = deploy_with_args("MockWideDecimalsPragma", array![100]);
        let address = deploy_with_args(
            "OracleV2", array![owner().into(), manager().into(), pragma.into(), TIMELOCK.into()],
        );
        let oracle = IOracleV2Dispatcher { contract_address: address };
        let price_oracle = IOracleDispatcher { contract_address: address };

        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        cheat_caller_address(address, manager(), CheatSpan::TargetCalls(1));
        oracle
            .add_pragma_asset(
                asset,
                OracleConfig {
                    pragma_key: PRAGMA_KEY,
                    timeout: 3600,
                    number_of_sources: 2,
                    start_time_offset: 0,
                    time_window: 0,
                    aggregation_mode: AggregationMode::Median,
                },
            );

        let price = price_oracle.price(asset);
        assert!(!price.is_valid, "an out of range decimals must be invalid");
        assert!(price.value == 0, "an out of range decimals must not report a value");
    }

    // ------------------------------------------------------------------------------------------
    // Anchor vs ceiling: `validated_scaled_config` checks `max_rate >= ref_rate` at proposal time,
    // but the anchor is re-taken on application. A rate that crosses `max_rate` during the timelock
    // would otherwise install `upper = max_rate < ref_rate` and invalidate the asset on every read.
    // ------------------------------------------------------------------------------------------

    #[test]
    #[should_panic(expected: "max-rate-below-anchor")]
    fn test_apply_rejects_an_anchor_above_the_ceiling() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);
        let underlying = env.oracle.scaled_config(asset).base_asset;

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                asset, scaled_config(underlying, asset, 1_000_000_000_000, 1_010_000_000_000_000_000),
            );

        // the rate crosses the proposed ceiling while the change sits in the timelock
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        wrapper.set_assets_per_share(1_050_000_000_000_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    #[should_panic(expected: "max-rate-below-anchor")]
    fn test_reanchor_rejects_an_anchor_above_the_ceiling() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);

        wrapper.set_assets_per_share(3 * SCALE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);
    }

    #[test]
    #[should_panic(expected: "invalid-zero-max-growth")]
    fn test_zero_max_growth_is_rejected() {
        // zero is the struct's unset value and pins the ceiling at `ref_rate`, so the first wei of
        // yield accrual would invalidate the route permanently
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        add_scaled(
            env,
            wrapper.contract_address,
            scaled_config(underlying, wrapper.contract_address, 0, 2 * SCALE.try_into().unwrap()),
        );
    }

    #[test]
    #[should_panic(expected: "wrapper-must-be-the-asset")]
    fn test_scaled_route_requires_the_wrapper_to_be_the_asset() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 200_000_000);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        add_scaled(
            env,
            asset,
            scaled_config(underlying, wrapper.contract_address, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
    }

    // ------------------------------------------------------------------------------------------
    // Delisting
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_deactivation_is_timelocked_and_prices_zero() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        assert!(env.price_oracle.price(asset).is_valid, "price not set up");

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
        let (is_pending, kind, eta) = env.oracle.pending_route_change(asset);
        assert!(is_pending, "a deactivation must register as pending even though its kind is None");
        assert!(kind == PriceRouteKind::None && eta == START_TIME + TIMELOCK, "deactivation not staged");
        assert!(env.price_oracle.price(asset).is_valid, "the route must survive the timelock");

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        assert!(env.oracle.route_kind(asset) == PriceRouteKind::None, "route not cleared");
        let price = env.price_oracle.price(asset);
        assert!(!price.is_valid && price.value == 0, "a deactivated asset must price zero and invalid");
        // and it is no longer usable as a quote leg
        assert!(!env.oracle.price_terminal(asset).is_valid, "a deactivated asset is not a terminal route");
        // its typed config survives, so reactivating is a route change and not a fresh listing
        assert!(env.oracle.chainlink_config(asset).feed.is_non_zero(), "the config must survive deactivation");
    }

    fn deactivate(env: Env, asset: ContractAddress, at: u64) {
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
        start_cheat_block_timestamp_global(at + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        assert!(!env.price_oracle.price(asset).is_valid, "asset not deactivated");
    }

    /// A deactivated asset comes back through the timelock, so the route it returns with is public
    /// for the whole delay, like any other change to a listed asset.
    #[test]
    fn test_deactivated_asset_is_reactivated_through_the_timelock() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        deactivate(env, asset, START_TIME);

        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        let (is_pending, kind, eta) = env.oracle.pending_route_change(asset);
        assert!(is_pending && kind == PriceRouteKind::Chainlink, "reactivation not staged");
        assert!(eta == START_TIME + 2 * TIMELOCK, "reactivation must wait a full timelock");
        assert!(!env.price_oracle.price(asset).is_valid, "the asset must stay inactive until the ETA");

        start_cheat_block_timestamp_global(eta);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        assert!(env.price_oracle.price(asset).value == 2 * SCALE, "asset not reactivated");
    }

    /// Relisting a deactivated asset would let `apply` of a `None` route and an `add_*` share one
    /// multicall: a live asset's route swapped for a config nobody saw during the timelock.
    #[test]
    #[should_panic(expected: "asset-previously-listed")]
    fn test_deactivated_asset_cannot_be_relisted_instantly() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        deactivate(env, asset, START_TIME);

        let feed = deploy_feed(8, 200_000_000);
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "asset-previously-listed")]
    fn test_deactivated_asset_cannot_be_relisted_under_another_kind() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        deactivate(env, asset, START_TIME);
        env.pragma.set_price(PRAGMA_KEY, 2 * SCALE.try_into().unwrap());
        add_pragma(env, asset, pragma_config_with(3600, 1));
    }

    #[test]
    #[should_panic(expected: "route-not-set")]
    fn test_a_never_listed_asset_cannot_be_proposed() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
    }

    #[test]
    #[should_panic(expected: "route-not-set")]
    fn test_deactivating_twice_is_rejected() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
    }

    #[test]
    fn test_cancelling_clears_the_staged_config() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);

        let (is_pending, kind, eta) = env.oracle.pending_route_change(asset);
        assert!(!is_pending && kind == PriceRouteKind::None && eta == 0, "cancellation not recorded");
        // the live route is untouched
        assert!(env.price_oracle.price(asset).value == SCALE, "cancelling must not touch the live route");
    }

    #[test]
    #[should_panic]
    fn test_constructor_rejects_a_zero_pragma_oracle() {
        deploy_with_args("OracleV2", array![owner().into(), manager().into(), Zero::zero(), TIMELOCK.into()]);
    }

    fn deploy_with_timelock(route_timelock: u64) -> IOracleV2Dispatcher {
        let pragma = deploy_contract("MockPragmaOracle");
        IOracleV2Dispatcher {
            contract_address: deploy_with_args(
                "OracleV2", array![owner().into(), manager().into(), pragma.into(), route_timelock.into()],
            ),
        }
    }

    #[test]
    fn test_constructor_accepts_the_route_timelock_bounds() {
        assert!(deploy_with_timelock(MIN_ROUTE_TIMELOCK).route_timelock() == MIN_ROUTE_TIMELOCK, "min not set");
        assert!(deploy_with_timelock(MAX_ROUTE_TIMELOCK).route_timelock() == MAX_ROUTE_TIMELOCK, "max not set");
    }

    /// A route change needs a notice period users can act on.
    #[test]
    #[should_panic]
    fn test_constructor_rejects_a_route_timelock_below_a_day() {
        deploy_with_timelock(MIN_ROUTE_TIMELOCK - 1);
    }

    /// An absurd timelock would overflow `propose` and `apply` and freeze every route for good.
    #[test]
    #[should_panic]
    fn test_constructor_rejects_a_route_timelock_above_30_days() {
        deploy_with_timelock(MAX_ROUTE_TIMELOCK + 1);
    }

    #[test]
    fn test_pragma_route_change_applies_after_the_timelock() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        assert!(env.price_oracle.price(asset).is_valid, "price not set up");

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_pragma_route(asset, pragma_config_with(3600, 9));
        assert!(env.price_oracle.price(asset).is_valid, "route changed before the timelock");

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        assert!(env.oracle.pragma_config(asset).number_of_sources == 9, "new config not applied");
        // the mock aggregates 2 sources, so the tightened requirement now fails closed
        assert!(!env.price_oracle.price(asset).is_valid, "the tightened source count must take effect");
    }

    /// A route change may also change the *kind*. The replaced kind's config is left behind in its
    /// own map, which is harmless only because `routes` is what dispatches every read.
    #[test]
    fn test_route_change_across_kinds() {
        let env = setup();
        let asset = setup_pragma_asset(env, pragma_config_with(3600, 2));
        assert!(env.oracle.route_kind(asset) == PriceRouteKind::Pragma, "route not set up");

        let feed = deploy_feed(8, 500_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        assert!(env.oracle.route_kind(asset) == PriceRouteKind::Chainlink, "kind not switched");
        assert!(env.price_oracle.price(asset).value == 5 * SCALE, "the new kind is not the one being read");
        // the old config is still in storage and is simply never consulted again
        assert!(env.oracle.pragma_config(asset).pragma_key == PRAGMA_KEY, "the replaced config is left in place");
    }

    #[test]
    fn test_reproposing_replaces_the_pending_change() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let first = deploy_feed(8, 200_000_000);
        let second = deploy_feed(8, 700_000_000);

        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(first.contract_address, 3600, Zero::zero()));

        // a second proposal supersedes the first and restarts the clock
        start_cheat_block_timestamp_global(START_TIME + 100);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(second.contract_address, 3600, Zero::zero()));
        let (is_pending, _, eta) = env.oracle.pending_route_change(asset);
        assert!(is_pending && eta == START_TIME + 100 + TIMELOCK, "the eta must restart with the new proposal");

        start_cheat_block_timestamp_global(START_TIME + 100 + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        assert!(env.price_oracle.price(asset).value == 7 * SCALE, "the superseding proposal must be the one applied");
    }

    #[test]
    #[should_panic(expected: "not-a-scaled-route")]
    fn test_reanchor_rejects_a_non_scaled_route() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_cancelling_is_manager_only() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_applying_is_manager_only() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_nominating_a_manager_is_manager_only() {
        let env = setup();
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.nominate_manager(alice());
    }

    #[test]
    #[should_panic(expected: "caller-not-new-manager")]
    fn test_only_the_nominee_can_accept_the_manager_role() {
        let env = setup();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.nominate_manager(alice());
        cheat_caller_address(env.oracle.contract_address, contract_address_const::<'bob'>(), CheatSpan::TargetCalls(1));
        env.oracle.accept_manager_ownership();
    }

    // ------------------------------------------------------------------------------------------
    // Upgrades. Owner gated, and guarded by `upgrade_name` so a class for a different contract
    // cannot be installed by mistake.
    // ------------------------------------------------------------------------------------------

    #[test]
    #[should_panic(expected: 'Caller is not the owner')]
    fn test_upgrade_is_owner_only() {
        let env = setup();
        let new_class = *declare("MockOracleV2Upgrade").unwrap().contract_class().class_hash;
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.upgrade(new_class, Option::None);
    }

    #[test]
    fn test_upgrade_replaces_the_class() {
        let env = setup();
        let new_class = *declare("MockOracleV2Upgrade").unwrap().contract_class().class_hash;
        cheat_caller_address(env.oracle.contract_address, owner(), CheatSpan::TargetCalls(1));
        env.oracle.upgrade(new_class, Option::None);
        let tag = IMockOracleV2UpgradeDispatcher { contract_address: env.oracle.contract_address }.tag();
        assert!(tag == 'MockOracleV2Upgrade', "the class was not replaced");
    }

    #[test]
    #[should_panic(expected: ('invalid upgrade name',))]
    fn test_upgrade_rejects_a_class_for_another_contract() {
        let env = setup();
        let wrong_class = *declare("MockPoolUpgrade").unwrap().contract_class().class_hash;
        cheat_caller_address(env.oracle.contract_address, owner(), CheatSpan::TargetCalls(1));
        env.oracle.upgrade(wrong_class, Option::None);
    }

    #[test]
    fn test_upgrade_runs_the_eic_before_replacing_the_class() {
        let env = setup();
        assert!(env.oracle.route_timelock() == TIMELOCK, "timelock not set up");
        let new_class = *declare("MockOracleV2Upgrade").unwrap().contract_class().class_hash;
        let eic_class = *declare("MockOracleV2EIC").unwrap().contract_class().class_hash;

        cheat_caller_address(env.oracle.contract_address, owner(), CheatSpan::TargetCalls(1));
        env.oracle.upgrade(new_class, Some((eic_class, array![172800].span())));
        // read through the pre-upgrade ABI, which the mock no longer implements, so go via storage
        let timelock = load(env.oracle.contract_address, selector!("route_timelock"), 1);
        assert!(*timelock[0] == 172800, "the eic did not migrate the timelock");
    }

    // ------------------------------------------------------------------------------------------
    // Events. §9's depeg monitoring and automated pausing is driven entirely off these, and the
    // oracle cannot emit from the read path at all (§2), so everything the monitor needs has to be
    // on a write. These tests pin that contract: what is staged, what went live, and what changed.
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_listing_emits_the_route_and_its_full_config() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000);
        let mut spy = spy_events();
        add_chainlink(env, asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        let config = ChainlinkConfig {
            feed: feed.contract_address, feed_decimals: 8, max_staleness: 3600, quote_asset: Zero::zero(),
        };
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetChainlinkConfig(
                            OracleV2::SetChainlinkConfig { asset, pending: false, config },
                        ),
                    ),
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetRoute(OracleV2::SetRoute { asset, kind: PriceRouteKind::Chainlink }),
                    ),
                ],
            );
    }

    /// The staged config is emitted at proposal time, not only when it lands, so the parameters of a
    /// pending change are reviewable for the whole delay (§7).
    #[test]
    fn test_proposal_emits_the_staged_config_and_the_eta() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);

        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 7200, Zero::zero()));

        let staged = ChainlinkConfig {
            feed: feed.contract_address, feed_decimals: 8, max_staleness: 7200, quote_asset: Zero::zero(),
        };
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::ProposeRouteChange(
                            OracleV2::ProposeRouteChange {
                                asset, kind: PriceRouteKind::Chainlink, eta: START_TIME + TIMELOCK,
                            },
                        ),
                    ),
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetChainlinkConfig(
                            OracleV2::SetChainlinkConfig { asset, pending: true, config: staged },
                        ),
                    ),
                ],
            );
        // and the same config is re-emitted as live when it is applied
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetChainlinkConfig(
                            OracleV2::SetChainlinkConfig { asset, pending: false, config: staged },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_cancellation_emits_what_was_cancelled() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        let feed = deploy_feed(8, 200_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_chainlink_route(asset, chainlink_config(feed.contract_address, 3600, Zero::zero()));

        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.cancel_route_change(asset);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::CancelRouteChange(
                            OracleV2::CancelRouteChange {
                                asset, kind: PriceRouteKind::Chainlink, eta: START_TIME + TIMELOCK,
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_deactivation_emits_a_none_route() {
        let env = setup();
        let (asset, _) = setup_usd_asset(env, 18, 100_000_000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.propose_none_route(asset);
        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);

        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetRoute(OracleV2::SetRoute { asset, kind: PriceRouteKind::None }),
                    ),
                ],
            );
    }

    /// §9 watches for any decrease in the wrapper rate, which needs the previous anchor alongside the
    /// new one — a single `ref_rate` would force the monitor to hold its own history.
    #[test]
    fn test_anchor_events_carry_the_previous_rate() {
        let env = setup();
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let asset = wrapper.contract_address;

        let mut spy = spy_events();
        add_scaled(env, asset, scaled_config(underlying, asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetAnchor(
                            OracleV2::SetAnchor {
                                asset,
                                previous_ref_rate: 0,
                                ref_rate: SCALE.try_into().unwrap(),
                                ref_timestamp: START_TIME,
                            },
                        ),
                    ),
                ],
            );

        start_cheat_block_timestamp_global(START_TIME + 1000);
        wrapper.set_assets_per_share(1_000_000_000_000_100_000);
        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.reanchor(asset);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetAnchor(
                            OracleV2::SetAnchor {
                                asset,
                                previous_ref_rate: SCALE.try_into().unwrap(),
                                ref_rate: 1_000_000_000_000_100_000,
                                ref_timestamp: START_TIME + 1000,
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_every_route_kind_emits_its_typed_config() {
        let env = setup();

        // Scaled
        let (underlying, _) = setup_usd_asset(env, 18, 100_000_000);
        let wrapper = deploy_wrapper(underlying, 18, SCALE);
        let scaled_asset = wrapper.contract_address;
        let mut spy = spy_events();
        add_scaled(
            env,
            scaled_asset,
            scaled_config(underlying, scaled_asset, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()),
        );
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetScaledConfig(
                            OracleV2::SetScaledConfig {
                                asset: scaled_asset, pending: false, config: env.oracle.scaled_config(scaled_asset),
                            },
                        ),
                    ),
                ],
            );

        // Pragma
        let pragma_asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let config = pragma_config_with(3600, 2);
        let mut spy = spy_events();
        add_pragma(env, pragma_asset, config);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetPragmaConfig(
                            OracleV2::SetPragmaConfig { asset: pragma_asset, pending: false, config },
                        ),
                    ),
                ],
            );
    }

    /// A `Scaled` route is the one kind whose applied config differs from the staged one: the anchor
    /// is re-taken from the wrapper on application (§6.3). Both versions must be on the wire, or a
    /// monitor reconciling the staged proposal against what landed would flag a false mismatch.
    #[test]
    fn test_scaled_apply_emits_the_re_anchored_config_not_the_staged_one() {
        let env = setup();
        let (asset, wrapper) = setup_scaled(env, 1_000_000_000_000);
        let underlying = env.oracle.scaled_config(asset).base_asset;

        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .propose_scaled_route(
                asset, scaled_config(underlying, asset, 2_000_000_000_000, 3 * SCALE.try_into().unwrap()),
            );
        let staged = ScaledConfig {
            base_asset: underlying,
            wrapper: asset,
            share_decimals: 18,
            underlying_decimals: 18,
            ref_rate: SCALE.try_into().unwrap(),
            ref_timestamp: START_TIME,
            max_growth_per_second: 2_000_000_000_000,
            min_rate_ratio: 990_000_000_000_000_000,
            max_rate: 3 * SCALE.try_into().unwrap(),
            anchor_headroom: 0,
        };
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetScaledConfig(
                            OracleV2::SetScaledConfig { asset, pending: true, config: staged },
                        ),
                    ),
                ],
            );

        start_cheat_block_timestamp_global(START_TIME + TIMELOCK);
        wrapper.set_assets_per_share(1_100_000_000_000_000_000);
        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.apply_route_change(asset);

        let applied = ScaledConfig {
            ref_rate: 1_100_000_000_000_000_000, ref_timestamp: START_TIME + TIMELOCK, ..staged,
        };
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetScaledConfig(
                            OracleV2::SetScaledConfig { asset, pending: false, config: applied },
                        ),
                    ),
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetAnchor(
                            OracleV2::SetAnchor {
                                asset,
                                previous_ref_rate: SCALE.try_into().unwrap(),
                                ref_rate: 1_100_000_000_000_000_000,
                                ref_timestamp: START_TIME + TIMELOCK,
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_manager_transfer_emits_both_steps() {
        let env = setup();
        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.nominate_manager(alice());
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.accept_manager_ownership();

        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::NominateManager(OracleV2::NominateManager { pending_manager: alice() }),
                    ),
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetManager(
                            OracleV2::SetManager { manager: alice(), previous_manager: manager() },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_upgrade_emits_the_eic_it_ran() {
        let env = setup();
        let new_class = *declare("MockOracleV2Upgrade").unwrap().contract_class().class_hash;
        let eic_class = *declare("MockOracleV2EIC").unwrap().contract_class().class_hash;

        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, owner(), CheatSpan::TargetCalls(1));
        env.oracle.upgrade(new_class, Some((eic_class, array![172800].span())));
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::ContractUpgraded(
                            OracleV2::ContractUpgraded {
                                new_implementation: new_class, eic_implementation: Some(eic_class),
                            },
                        ),
                    ),
                ],
            );
    }

    // ------------------------------------------------------------------------------------------
    // Pair invariance through the real `Pool` contract
    //
    // The fork tests assert this property on oracle outputs, reproducing the pool's solvency formula
    // in the test. That is necessary there — no V2 pool exists on mainnet to call — but it means those
    // tests rely on a *copy* of `common::calculate_collateral_and_debt_value`, and skip share
    // accounting and interest accrual entirely.
    //
    // These run the same property through the real `Pool`: a real position, real collateral shares,
    // real `nominal_debt` and rate accumulator, and the pool's own `check_collateralization`. The only
    // mocks are the price *sources* and the tokens, which is the right place for them — the property is
    // about the oracle's composition structure, not about which ERC-20 is involved.
    // ------------------------------------------------------------------------------------------

    /// Pool with a `Scaled` wrapper as collateral and its own underlying as debt, plus a funded
    /// position. Returns the pool, the wrapper, the underlying and the underlying's feed.
    fn setup_wrapper_pool(
        env: Env, max_ltv: u256,
    ) -> (
        IPoolDispatcher, ContractAddress, ContractAddress, IMockChainlinkFeedDispatcher, IMockWrapperTokenDispatcher,
    ) {
        let underlying = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(8, 100_000_000); // the underlying at $1 to start
        add_chainlink(env, underlying, chainlink_config(feed.contract_address, 3600, Zero::zero()));
        // an ERC-20 that is also ERC-4626 shaped, so the pool can hold it and the router can price it
        let wrapper = deploy_with_args(
            "MockWrapperToken",
            array![
                underlying.into(),
                18,
                1_200_000_000_000_000_000, // rate 1.2
                0,
                (100 * SCALE).low.into(),
                (100 * SCALE).high.into(),
                alice().into(),
            ],
        );
        let wrapper_mock = IMockWrapperTokenDispatcher { contract_address: wrapper };
        add_scaled(env, wrapper, scaled_config(underlying, wrapper, 1_000_000_000_000, 2 * SCALE.try_into().unwrap()));

        let curator = contract_address_const::<'curator'>();
        let pool = IPoolDispatcher {
            contract_address: deploy_with_args(
                "Pool", array!['PoolName', owner().into(), curator.into(), env.oracle.contract_address.into()],
            ),
        };

        let collateral_token = IERC20Dispatcher { contract_address: wrapper };
        let debt_token = IERC20Dispatcher { contract_address: underlying };

        // `add_asset` takes an INFLATION_FEE deposit from the curator, so the curator needs a balance
        // of both assets, not just of the one it supplies
        cheat_caller_address(underlying, alice(), CheatSpan::TargetCalls(1));
        debt_token.transfer(curator, 10 * SCALE);
        cheat_caller_address(wrapper, alice(), CheatSpan::TargetCalls(1));
        collateral_token.transfer(curator, 10 * SCALE);
        for account in array![alice(), curator] {
            cheat_caller_address(underlying, account, CheatSpan::TargetCalls(1));
            debt_token.approve(pool.contract_address, 100 * SCALE);
            cheat_caller_address(wrapper, account, CheatSpan::TargetCalls(1));
            collateral_token.approve(pool.contract_address, 100 * SCALE);
        }

        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(wrapper), interest_rate_config());
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(underlying), interest_rate_config());
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .set_pair_config(
                wrapper,
                underlying,
                PairConfig { max_ltv: max_ltv.try_into().unwrap(), liquidation_factor: 0, debt_cap: 0 },
            );
        (pool, wrapper, underlying, feed, wrapper_mock)
    }

    /// The property, through the real pool: a wrapper-collateral / underlying-debt position is solvent
    /// or not according to the conversion rate alone. Sweeping the underlying's USD price over five
    /// orders of magnitude must not move the verdict, the collateral-to-debt value ratio, or anything
    /// else `check_collateralization` reports beyond a proportional rescaling of both values.
    #[test]
    fn test_pool_wrapper_position_solvency_ignores_the_underlying_price() {
        let env = setup();
        let max_ltv = 80 * PERCENT;
        let (pool, wrapper, underlying, feed, _) = setup_wrapper_pool(env, max_ltv);

        // the curator supplies the debt asset so there is something to borrow
        let curator = contract_address_const::<'curator'>();
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: underlying,
                    debt_asset: wrapper,
                    user: curator,
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (5 * SCALE).into() },
                    debt: Default::default(),
                },
            );

        // alice posts 1 wrapper unit and borrows 0.9 underlying — inside 80% of a 1.2 rate
        cheat_caller_address(pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: wrapper,
                    debt_asset: underlying,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: SCALE.into() },
                    debt: Amount { denomination: AmountDenomination::Assets, value: (9 * SCALE / 10).into() },
                },
            );

        let (solvent, first_collateral_value, first_debt_value) = pool
            .check_collateralization(wrapper, underlying, alice());
        assert!(solvent, "the position must start out solvent");
        let reference_ltv = first_debt_value * SCALE / first_collateral_value;

        // sweep the shared leg. Both values rescale, the ratio does not.
        for answer in array![1_u128, 1_000_000, 100_000_000, 10_000_000_000, 1_000_000_000_000] {
            feed.set_answer(answer);
            let (solvent, collateral_value, debt_value) = pool.check_collateralization(wrapper, underlying, alice());
            assert!(solvent, "solvency must not depend on the underlying's USD price (answer {})", answer);
            assert!(collateral_value != 0 && debt_value != 0, "both legs must still value");
            let ltv = debt_value * SCALE / collateral_value;
            assert_approx(ltv, reference_ltv, 1_000_000_000, "the LTV moved with the underlying's price");

            // and the pool's own numbers are exactly the formula the fork tests mirror
            let collateral_price = pool.price(wrapper).value;
            let debt_price = pool.price(underlying).value;
            assert!(
                collateral_value == u256_mul_div(SCALE, collateral_price, SCALE, Rounding::Floor),
                "collateral value is not floor(collateral x price / scale)",
            );
            // the debt side ceils, and carries accrued interest, so it is bounded rather than exact
            assert!(
                debt_value >= u256_mul_div(9 * SCALE / 10, debt_price, SCALE, Rounding::Ceil),
                "debt value is below the principal it was opened with",
            );
            assert!(solvent == is_collateralized(collateral_value, debt_value, max_ltv), "verdict formula mismatch");
        }
    }

    /// The converse, through the real pool: the conversion rate is what moves solvency. A fall in the
    /// wrapper's rate liquidates the same position that no amount of underlying-price movement could.
    #[test]
    fn test_pool_wrapper_position_solvency_tracks_the_conversion_rate() {
        let env = setup();
        let max_ltv = 80 * PERCENT;
        let (pool, wrapper, underlying, _, wrapper_mock) = setup_wrapper_pool(env, max_ltv);

        let curator = contract_address_const::<'curator'>();
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: underlying,
                    debt_asset: wrapper,
                    user: curator,
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (5 * SCALE).into() },
                    debt: Default::default(),
                },
            );
        cheat_caller_address(pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: wrapper,
                    debt_asset: underlying,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: SCALE.into() },
                    debt: Amount { denomination: AmountDenomination::Assets, value: (9 * SCALE / 10).into() },
                },
            );
        let (solvent, _, _) = pool.check_collateralization(wrapper, underlying, alice());
        assert!(solvent, "the position must start out solvent");

        // 0.9 of debt at 80% LTV needs a rate of at least 0.9 / 0.8 = 1.125, so 1.15 still holds
        wrapper_mock.set_assets_per_share(1_150_000_000_000_000_000);
        let (solvent, _, _) = pool.check_collateralization(wrapper, underlying, alice());
        assert!(solvent, "a rate of 1.15 still covers 0.9 of debt at 80% LTV");

        // and 1.10 is below the threshold, so the same position is now liquidatable
        wrapper_mock.set_assets_per_share(1_100_000_000_000_000_000);
        let (solvent, _, _) = pool.check_collateralization(wrapper, underlying, alice());
        assert!(!solvent, "a rate of 1.10 must not, so the conversion rate is what determines solvency");
    }

    /// The curator supplies the underlying and alice borrows 0.9 of it against 1 wrapper unit — the
    /// healthy position of the two tests above.
    fn open_wrapper_position(pool: IPoolDispatcher, wrapper: ContractAddress, underlying: ContractAddress) {
        let curator = contract_address_const::<'curator'>();
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: underlying,
                    debt_asset: wrapper,
                    user: curator,
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (5 * SCALE).into() },
                    debt: Default::default(),
                },
            );
        cheat_caller_address(pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: wrapper,
                    debt_asset: underlying,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: SCALE.into() },
                    debt: Amount { denomination: AmountDenomination::Assets, value: (9 * SCALE / 10).into() },
                },
            );
        let (solvent, _, _) = pool.check_collateralization(wrapper, underlying, alice());
        assert!(solvent, "the position must start out solvent");
    }

    /// §6.0, part 1 of the fix, through the real pool: a *dead* collateral source (the wrapper's rate
    /// answering zero) surfaces a zero collateral value. Without `assert_security_invariants` first,
    /// this top-up of a healthy position was rejected as `dusty-collateral-balance` (the zero value reads
    /// as below the floor), and a borrow as `not-collateralized`; now the pool names the oracle. Even
    /// adding collateral is refused while the price is unknown.
    #[test]
    #[should_panic(expected: "invalid-oracle")]
    fn test_pool_names_the_oracle_when_a_dead_source_blocks_an_update() {
        let env = setup();
        let (pool, wrapper, underlying, _, wrapper_mock) = setup_wrapper_pool(env, 80 * PERCENT);
        open_wrapper_position(pool, wrapper, underlying);

        wrapper_mock.set_assets_per_share(0);
        let price = pool.price(wrapper);
        assert!(!price.is_valid && price.value == 0, "fixture: the collateral source must be dead");
        let (_, collateral_value, debt_value) = pool.check_collateralization(wrapper, underlying, alice());
        assert!(collateral_value == 0 && debt_value != 0, "fixture: this is the state that reads as underwater");

        cheat_caller_address(pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: wrapper,
                    debt_asset: underlying,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (SCALE / 10).into() },
                    debt: Default::default(),
                },
            );
    }

    /// §6.0, part 2 of the fix: the same dead source blocks liquidation by name. Without the explicit
    /// check in `liquidate_position`, this reverted on `mul_div division by zero` inside
    /// `compute_liquidation_amounts` — safe, but by accident rather than by a stated rule.
    #[test]
    #[should_panic(expected: "invalid-oracle")]
    fn test_pool_names_the_oracle_when_a_dead_source_blocks_a_liquidation() {
        let env = setup();
        let (pool, wrapper, underlying, _, wrapper_mock) = setup_wrapper_pool(env, 80 * PERCENT);
        open_wrapper_position(pool, wrapper, underlying);

        wrapper_mock.set_assets_per_share(0);
        assert!(!pool.price(wrapper).is_valid, "fixture: the collateral source must be dead");

        let curator = contract_address_const::<'curator'>();
        cheat_caller_address(pool.contract_address, curator, CheatSpan::TargetCalls(1));
        pool
            .liquidate_position(
                LiquidatePositionParams {
                    collateral_asset: wrapper,
                    debt_asset: underlying,
                    user: alice(),
                    min_collateral_to_receive: 0,
                    debt_to_repay: 1000,
                },
            );
    }

    #[test]
    fn test_manager_two_step_transfer() {
        let env = setup();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.nominate_manager(alice());
        assert!(env.oracle.pending_manager() == alice(), "nomination not recorded");

        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.accept_manager_ownership();
        assert!(env.oracle.manager() == alice(), "manager not transferred");
        assert!(env.oracle.pending_manager() == Zero::zero(), "pending manager not cleared");
    }
}
