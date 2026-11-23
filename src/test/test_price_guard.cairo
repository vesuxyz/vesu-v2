/// The price guard (Oracle_Redesign.md §6.7): the router's `price_check` and the pool's opt-in use of
/// it before liquidations and risk-raising actions.
#[cfg(test)]
mod TestPriceGuard {
    use alexandria_math::i257::I257Trait;
    use core::byte_array::BYTE_ARRAY_MAGIC;
    use core::num::traits::Zero;
    use openzeppelin::token::erc20::{ERC20ABIDispatcher as IERC20Dispatcher, ERC20ABIDispatcherTrait};
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, cheat_caller_address, spy_events, start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, contract_address_const};
    use vesu::data_model::{
        Amount, AmountDenomination, AssetParams, LiquidatePositionParams, ModifyPositionParams, PairConfig,
    };
    use vesu::interest_rate_model::InterestRateConfig;
    use vesu::oracle::{IOracleDispatcher, IOracleDispatcherTrait, OracleConfig};
    use vesu::oracle_v2::{
        ChainlinkConfig, GuardConfig, IOracleV2Dispatcher, IOracleV2DispatcherTrait, IPriceGuardDispatcher,
        IPriceGuardDispatcherTrait, MAX_JUMP_LOOKBACK, OracleV2, ScaledConfig,
    };
    use vesu::pool::{IPoolDispatcher, IPoolDispatcherTrait, IPoolSafeDispatcher, IPoolSafeDispatcherTrait};
    use vesu::test::mock_oracle::{IMockPragmaOracleDispatcher, IMockPragmaOracleDispatcherTrait};
    use vesu::test::mock_oracle_v2::{
        IMockChainlinkFeedDispatcher, IMockChainlinkFeedDispatcherTrait, IMockERC4626Dispatcher,
    };
    use vesu::test::setup_v2::{deploy_asset_with_decimals, deploy_contract, deploy_with_args};
    use vesu::units::{PERCENT, SCALE};
    use vesu::vendor::pragma::AggregationMode;

    const TIMELOCK: u64 = 86400;
    const START_TIME: u64 = 1_000_000;
    const HOLD: u64 = 600;
    const ONE: u128 = 100_000_000; // 1.00000000 on an 8 decimal feed

    fn owner() -> ContractAddress {
        contract_address_const::<'owner'>()
    }

    fn manager() -> ContractAddress {
        contract_address_const::<'manager'>()
    }

    fn curator() -> ContractAddress {
        contract_address_const::<'curator'>()
    }

    fn alice() -> ContractAddress {
        contract_address_const::<'alice'>()
    }

    fn pct(percent: u256) -> u128 {
        (percent * PERCENT).try_into().unwrap()
    }

    #[derive(Copy, Drop)]
    struct Env {
        oracle: IOracleV2Dispatcher,
        price_oracle: IOracleDispatcher,
        guard: IPriceGuardDispatcher,
        pragma: IMockPragmaOracleDispatcher,
    }

    fn setup() -> Env {
        start_cheat_block_timestamp_global(START_TIME);
        let pragma = IMockPragmaOracleDispatcher { contract_address: deploy_contract("MockPragmaOracle") };
        let address = deploy_with_args(
            "OracleV2", array![owner().into(), manager().into(), pragma.contract_address.into(), TIMELOCK.into()],
        );
        Env {
            oracle: IOracleV2Dispatcher { contract_address: address },
            price_oracle: IOracleDispatcher { contract_address: address },
            guard: IPriceGuardDispatcher { contract_address: address },
            pragma,
        }
    }

    fn deploy_feed(answer: u128) -> IMockChainlinkFeedDispatcher {
        IMockChainlinkFeedDispatcher {
            contract_address: deploy_with_args("MockChainlinkFeed", array![8, answer.into()]),
        }
    }

    /// A USD quoted Chainlink asset whose feed's only round dates from well before the start, so that
    /// the next `push_round` is a move with a readable history.
    fn usd_asset(env: Env, answer: u128) -> (ContractAddress, IMockChainlinkFeedDispatcher) {
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(answer);
        feed.set_updated_at(START_TIME - 1000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                asset,
                ChainlinkConfig {
                    feed: feed.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset: Zero::zero(),
                },
            );
        (asset, feed)
    }

    fn set_guard(env: Env, asset: ContractAddress, max_deviation: u128, max_jump: u128) {
        let jump_hold = if max_jump == 0 {
            0
        } else {
            HOLD
        };
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, GuardConfig { max_deviation, max_jump, jump_hold });
    }

    /// Points the reference of `asset` at its own Pragma key, priced at `price` [SCALE].
    fn set_reference(env: Env, asset: ContractAddress, key: felt252, price: u256) {
        env.pragma.set_price(key, price.try_into().unwrap());
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .set_reference_pragma_config(
                asset,
                OracleConfig {
                    pragma_key: key,
                    timeout: 3600,
                    number_of_sources: 2,
                    start_time_offset: 0,
                    time_window: 0,
                    aggregation_mode: AggregationMode::Median,
                },
            );
    }

    fn assert_reverts_with<T, +Drop<T>>(result: Result<T, Array<felt252>>, expected: ByteArray) {
        match result {
            Result::Ok(_) => panic!("expected a revert with {}", expected),
            Result::Err(panic_data) => {
                let mut serialized = array![BYTE_ARRAY_MAGIC];
                expected.serialize(ref serialized);
                let mut matches = panic_data.len() >= serialized.len();
                let mut i = 0;
                while matches && i != serialized.len() {
                    matches = *panic_data.at(i) == *serialized.at(i);
                    i += 1;
                }
                assert!(matches, "unexpected revert reason, expected {}", expected);
            },
        }
    }

    // ------------------------------------------------------------------------------------------
    // Configuration
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_guard_config_round_trips_and_emits() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        let config = GuardConfig { max_deviation: pct(3), max_jump: pct(10), jump_hold: HOLD };
        let mut spy = spy_events();
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, config);
        spy
            .assert_emitted(
                @array![
                    (
                        env.oracle.contract_address,
                        OracleV2::Event::SetGuardConfig(OracleV2::SetGuardConfig { asset, config }),
                    ),
                ],
            );
        assert!(env.oracle.guard_config(asset) == config, "guard config not stored");
    }

    #[test]
    #[should_panic(expected: "caller-not-manager")]
    fn test_guard_config_is_manager_only() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        cheat_caller_address(env.oracle.contract_address, alice(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, GuardConfig { max_deviation: pct(3), max_jump: 0, jump_hold: 0 });
    }

    #[test]
    #[should_panic(expected: "invalid-max-deviation")]
    fn test_guard_config_rejects_a_deviation_above_one() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, pct(101), 0);
    }

    #[test]
    #[should_panic(expected: "invalid-max-jump")]
    fn test_guard_config_rejects_a_jump_above_one() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(101));
    }

    #[test]
    #[should_panic(expected: "invalid-jump-hold")]
    fn test_guard_config_rejects_a_hold_above_a_day() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, GuardConfig { max_deviation: 0, max_jump: pct(10), jump_hold: 86401 });
    }

    #[test]
    #[should_panic(expected: "jump-hold-mismatch")]
    fn test_guard_config_rejects_a_threshold_without_a_hold() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, GuardConfig { max_deviation: 0, max_jump: pct(10), jump_hold: 0 });
    }

    #[test]
    #[should_panic(expected: "jump-hold-mismatch")]
    fn test_guard_config_rejects_a_hold_without_a_threshold() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env.oracle.set_guard_config(asset, GuardConfig { max_deviation: 0, max_jump: 0, jump_hold: HOLD });
    }

    // ------------------------------------------------------------------------------------------
    // price_check: off by default
    // ------------------------------------------------------------------------------------------

    /// With no guard config every check is off: a wild reference and a halving feed are confirmed,
    /// and nothing is read or reported.
    #[test]
    fn test_an_unconfigured_asset_is_confirmed() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_reference(env, asset, 'REF/USD', 10 * SCALE);
        feed.push_round(50 * ONE, START_TIME);

        let check = env.guard.price_check(asset);
        assert!(check.confirmed, "no config must mean no check");
        assert!(check.deviation == 0 && !check.has_reference, "an off deviation check must not measure");
        assert!(check.jump == 0 && !check.has_history, "an off jump check must not measure");
    }

    // ------------------------------------------------------------------------------------------
    // price_check: deviation
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_deviation_up_to_the_bound_is_confirmed() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, pct(3), 0);

        // exactly 3% above the routed $100
        set_reference(env, asset, 'REF/USD', 103 * SCALE);
        let check = env.guard.price_check(asset);
        assert!(check.has_reference && check.deviation == 3 * PERCENT, "deviation not measured");
        assert!(check.confirmed, "a deviation at the bound must pass");

        // and one wei past it
        set_reference(env, asset, 'REF/USD', 103 * SCALE + 100);
        assert!(!env.guard.price_check(asset).confirmed, "a deviation past the bound must hold");
    }

    #[test]
    fn test_deviation_holds_in_either_direction() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, pct(3), 0);
        set_reference(env, asset, 'REF/USD', 50 * SCALE);
        // the gap is measured on the smaller price: 50 on 50, and 100 on 100
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && check.deviation == 100 * PERCENT, "a reference at half must hold");
        set_reference(env, asset, 'REF/USD', 200 * SCALE);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && check.deviation == 100 * PERCENT, "a reference at double must hold");
    }

    /// A USD quoted Chainlink asset on an 18 decimal feed, so that the routed price can be set to
    /// the wei, as the reference can.
    fn usd_asset_to_the_wei(env: Env, price: u256) -> (ContractAddress, IMockChainlinkFeedDispatcher) {
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let answer: u128 = price.try_into().unwrap();
        let feed = IMockChainlinkFeedDispatcher {
            contract_address: deploy_with_args("MockChainlinkFeed", array![18, answer.into()]),
        };
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                asset,
                ChainlinkConfig {
                    feed: feed.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset: Zero::zero(),
                },
            );
        (asset, feed)
    }

    /// The same two prices measure the same whichever source reads the higher one: $2,000 against
    /// $2,400 is 400 on 2,000, 20%, both ways round, and is held under an 18% bound both ways round.
    /// Measured on the routed price instead, a routed $2,400 would read 16.7% and pass.
    #[test]
    fn test_deviation_is_the_same_with_the_two_prices_swapped() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 2000 * ONE);
        set_guard(env, asset, pct(18), 0);

        set_reference(env, asset, 'REF/USD', 2400 * SCALE);
        let reference_higher = env.guard.price_check(asset);
        assert!(reference_higher.has_reference && reference_higher.deviation == 20 * PERCENT, "400 on 2,000 is 20%");
        assert!(!reference_higher.confirmed, "20% must hold under an 18% bound");

        feed.set_answer(2400 * ONE);
        set_reference(env, asset, 'REF/USD', 2000 * SCALE);
        assert!(env.price_oracle.price(asset).value == 2400 * SCALE, "fixture: the routed price is now the higher");
        let routed_higher = env.guard.price_check(asset);
        assert!(routed_higher.has_reference && routed_higher.deviation == 20 * PERCENT, "swapped, still 20%");
        assert!(!routed_higher.confirmed, "swapped, 20% must still hold under an 18% bound");

        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid && deviation == 20 * PERCENT, "the view reports the same measurement");
    }

    /// The bound sits at the same place in both directions: a gap of exactly 3% of the smaller price
    /// is confirmed whichever source is the higher one, and one unit of deviation more is held. With
    /// the smaller price at exactly $1, one wei of gap is one unit of deviation.
    #[test]
    fn test_deviation_bound_is_the_same_in_both_directions() {
        let env = setup();
        let at_the_bound = 103 * PERCENT; // $1.03

        // the reference is the higher price
        let (asset, _) = usd_asset_to_the_wei(env, SCALE);
        set_guard(env, asset, pct(3), 0);
        set_reference(env, asset, 'REF/USD', at_the_bound);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.deviation == 3 * PERCENT, "a reference 3% above must pass");
        set_reference(env, asset, 'REF/USD', at_the_bound + 1);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && check.deviation == 3 * PERCENT + 1, "a reference past 3% above must hold");

        // the routed price is the higher one
        let (asset, feed) = usd_asset_to_the_wei(env, at_the_bound);
        set_guard(env, asset, pct(3), 0);
        set_reference(env, asset, 'REF/USD', SCALE);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.deviation == 3 * PERCENT, "a routed price 3% above must pass");
        feed.set_answer((at_the_bound + 1).try_into().unwrap());
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && check.deviation == 3 * PERCENT + 1, "a routed price past 3% above must hold");
    }

    /// A gap too large to express is still a gap. A composite route can price an asset anywhere in
    /// the u256 range, and against a reference of one wei the quotient no longer fits: the guard
    /// reports the largest deviation there is and holds, at any bound, instead of reverting.
    #[test]
    fn test_an_unrepresentable_deviation_holds_without_reverting() {
        let env = setup();
        // 1e28 of a quote asset that is itself worth $1e30: $1e58, or 1e76 in SCALE, which is just
        // inside the u256 range
        let (quote, _) = usd_asset(env, 1_000_000_000_000_000_000_000_000_000_000 * ONE);
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio = deploy_feed(10_000_000_000_000_000_000_000_000_000 * ONE);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                asset,
                ChainlinkConfig {
                    feed: ratio.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset: quote,
                },
            );
        let routed = env.price_oracle.price(asset);
        assert!(routed.is_valid, "fixture: the composed price must fit and be valid");
        // (routed - 1) * SCALE has to overflow a u256 for the quotient not to fit
        let max: u256 = core::num::traits::Bounded::MAX;
        assert!(routed.value > max / SCALE + 1, "fixture: the routed price must be large enough");

        set_guard(env, asset, pct(100), 0);
        set_reference(env, asset, 'REF/USD', 1);
        assert!(env.oracle.reference_price(asset).is_valid, "fixture: a one wei reference is valid");

        let check = env.guard.price_check(asset);
        assert!(check.has_reference, "the gap is measured");
        assert!(check.deviation == max, "an unrepresentable gap reads as the largest value");
        assert!(!check.confirmed, "and holds even at the widest bound");

        let (deviation, is_valid) = env.oracle.reference_deviation(asset);
        assert!(is_valid && deviation == max, "the view must not revert either");
    }

    /// A broken reference must never be able to hold liquidations by going dark: dead, stale and unset
    /// references measure nothing and pass.
    #[test]
    fn test_a_dead_stale_or_unset_reference_passes() {
        let env = setup();
        let (asset, _) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, pct(3), 0);

        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_reference, "an unset reference must pass");

        set_reference(env, asset, 'REF/USD', 50 * SCALE);
        assert!(!env.guard.price_check(asset).confirmed, "fixture: a live divergent reference holds");

        env.pragma.set_last_updated_timestamp('REF/USD', START_TIME - 3601);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_reference, "a stale reference must pass");

        env.pragma.set_last_updated_timestamp('REF/USD', 0);
        env.pragma.set_price('REF/USD', 0);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_reference, "a dead reference must pass");

        // clearing the reference is the manager's immediate lever
        set_reference(env, asset, 'REF/USD', 50 * SCALE);
        assert!(!env.guard.price_check(asset).confirmed, "fixture: the divergent reference is back");
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .set_reference_pragma_config(
                asset,
                OracleConfig {
                    pragma_key: 0,
                    timeout: 0,
                    number_of_sources: 0,
                    start_time_offset: 0,
                    time_window: 0,
                    aggregation_mode: AggregationMode::Median,
                },
            );
        assert!(env.guard.price_check(asset).confirmed, "a cleared reference must pass");
    }

    // ------------------------------------------------------------------------------------------
    // price_check: jump
    // ------------------------------------------------------------------------------------------

    #[test]
    fn test_a_jump_past_the_bound_holds_for_the_hold() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));

        // the price halves at START_TIME
        feed.push_round(50 * ONE, START_TIME);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed, "a halving must hold");
        assert!(check.has_history && check.jump == 50 * PERCENT, "jump not measured against the earlier round");

        start_cheat_block_timestamp_global(START_TIME + HOLD - 1);
        assert!(!env.guard.price_check(asset).confirmed, "the hold must last its full length");

        start_cheat_block_timestamp_global(START_TIME + HOLD);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed, "a price that has stood for the hold must pass");
        assert!(check.has_history && check.jump == 0, "a price that has stood has not moved within the hold");
    }

    #[test]
    fn test_a_jump_within_the_bound_is_confirmed() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        feed.push_round(95 * ONE, START_TIME);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.jump == 5 * PERCENT, "a 5% move under a 10% bound must pass");
    }

    /// The hold runs from the move, not from the latest round: a feed that keeps confirming the wrong
    /// price every couple of minutes must not release it at its next update.
    #[test]
    fn test_later_rounds_at_the_new_price_do_not_release_the_hold() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));

        feed.push_round(50 * ONE, START_TIME);
        feed.push_round(50 * ONE, START_TIME + 140);
        feed.push_round(50 * ONE, START_TIME + 280);
        start_cheat_block_timestamp_global(START_TIME + 300);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && check.jump == 50 * PERCENT, "later rounds must not release the hold");

        start_cheat_block_timestamp_global(START_TIME + HOLD + 1);
        assert!(env.guard.price_check(asset).confirmed, "the hold must end one hold after the move");
    }

    /// Without a readable history the check has nothing to compare with and passes.
    #[test]
    fn test_a_jump_without_history_passes() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        // the only round is current, and the mock has nothing before it
        feed.set_updated_at(START_TIME);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history, "no history must pass");
    }

    #[test]
    fn test_a_dead_feed_passes_the_jump_check() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        feed.push_round(50 * ONE, START_TIME);
        feed.set_should_panic(true);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history, "a dead feed has no history to hold on");
        // the price itself is invalid, which the pool rejects on its own
        assert!(!env.price_oracle.price(asset).is_valid, "fixture: the price must be invalid");
    }

    /// The lookback is bounded: a move older than `MAX_JUMP_LOOKBACK` rounds is not seen, even inside
    /// the hold. This pins the gas bound and its cost.
    #[test]
    fn test_the_lookback_is_capped() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));

        feed.push_round(50 * ONE, START_TIME);
        let mut i: u64 = 1;
        while i <= MAX_JUMP_LOOKBACK.into() {
            feed.push_round(50 * ONE, START_TIME + i);
            i += 1;
        }
        start_cheat_block_timestamp_global(START_TIME + 100);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.has_history, "a move past the lookback is not seen");

        // one round fewer and the move is back in range
        let (other, other_feed) = usd_asset(env, 100 * ONE);
        set_guard(env, other, 0, pct(10));
        start_cheat_block_timestamp_global(START_TIME);
        other_feed.push_round(50 * ONE, START_TIME);
        let mut i: u64 = 1;
        while i < MAX_JUMP_LOOKBACK.into() {
            other_feed.push_round(50 * ONE, START_TIME + i);
            i += 1;
        }
        start_cheat_block_timestamp_global(START_TIME + 100);
        assert!(!env.guard.price_check(other).confirmed, "a move within the lookback must hold");
    }

    /// A feed that switches aggregator starts a new phase, and the answers of the previous phase cannot
    /// be reached from the new one. A 30% move across the switch is therefore not measured; the check
    /// must hold rather than pass, and say that it has no history.
    #[test]
    fn test_a_new_phase_inside_the_hold_holds() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        // phase 1 has stood at 100 since well before the window; phase 2 opens at 130
        feed.start_phase(100 * ONE, START_TIME - 900);
        assert!(env.guard.price_check(asset).confirmed, "fixture: nothing has moved");
        feed.start_phase(130 * ONE, START_TIME);

        let check = env.guard.price_check(asset);
        assert!(!check.confirmed, "a new phase inside the hold must hold");
        assert!(!check.has_history && check.jump == 0, "nothing of the previous phase can be measured");
        // the price itself is untouched
        assert!(env.price_oracle.price(asset).is_valid, "the guard must not invalidate the price");
    }

    /// The hold at a phase start is bounded: it ends `jump_hold` after the new phase's first round.
    #[test]
    fn test_a_new_phase_is_released_after_the_hold() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        feed.start_phase(100 * ONE, START_TIME - 900);
        feed.start_phase(130 * ONE, START_TIME);

        start_cheat_block_timestamp_global(START_TIME + HOLD - 1);
        assert!(!env.guard.price_check(asset).confirmed, "the hold must last its full length");

        start_cheat_block_timestamp_global(START_TIME + HOLD);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed, "a first round that has stood for the hold must pass");
        assert!(check.has_history && check.jump == 0, "a price that has stood has not moved within the hold");
    }

    /// Further rounds of the new phase do not release the hold: the walk still arrives at the phase's
    /// first round inside the window. It ends once that round is at or before the window start.
    #[test]
    fn test_later_rounds_of_a_new_phase_do_not_release_the_hold() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        feed.start_phase(100 * ONE, START_TIME - 900);
        feed.start_phase(130 * ONE, START_TIME);
        feed.push_round(130 * ONE, START_TIME + 140);
        feed.push_round(131 * ONE, START_TIME + 280);

        start_cheat_block_timestamp_global(START_TIME + 300);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed && !check.has_history, "later rounds must not release the hold");

        start_cheat_block_timestamp_global(START_TIME + HOLD - 1);
        assert!(!env.guard.price_check(asset).confirmed, "the hold must last until the first round leaves");

        // the first round is now the round at the window start: the walk ends there, inside the phase
        start_cheat_block_timestamp_global(START_TIME + HOLD);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.has_history, "the hold must end one hold after the first round");
    }

    /// An aggregator that was already publishing before the feed switched to it brings its own
    /// history: the walk ends at a round at or before the window start and never reaches the phase
    /// start, so there is no hold, and its rounds are checked like any others.
    #[test]
    fn test_a_new_phase_with_its_own_history_is_checked_as_usual() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        feed.start_phase(100 * ONE, START_TIME - 900);
        // phase 2: the first round predates the window, the later ones are inside it
        feed.start_phase(130 * ONE, START_TIME - 700);
        feed.push_round(132 * ONE, START_TIME - 200);
        feed.push_round(135 * ONE, START_TIME);

        let check = env.guard.price_check(asset);
        assert!(check.confirmed && check.has_history, "a phase with its own history must pass");
        assert!(check.jump != 0 && check.jump < 4 * PERCENT, "the largest move is 130 to 135");

        // a move past the bound among those rounds is an ordinary jump
        feed.push_round(100 * ONE, START_TIME + 10);
        start_cheat_block_timestamp_global(START_TIME + 10);
        let check = env.guard.price_check(asset);
        assert!(!check.confirmed, "a move past the bound must hold");
        // the largest move is against the 135 round, relative to it
        assert!(check.has_history && check.jump == 35 * SCALE / 135, "jump not measured against the earlier rounds");
    }

    /// The first round of a feed's first phase has nothing before it anywhere, so it passes as a feed
    /// without history does.
    #[test]
    fn test_the_first_round_of_the_first_phase_passes() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, 0, pct(10));
        // the mock's ids start without a phase; one phase start gives id 2^128 + 1
        feed.start_phase(130 * ONE, START_TIME);
        let first_round: felt252 = 0x100000000000000000000000000000001;
        assert!(feed.latest_round_data().round_id == first_round, "fixture: not the first round of phase 1");

        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history, "a brand-new feed must pass");
    }

    /// A composite route holds when its quote leg is at a phase start, as it does on a quote leg jump.
    #[test]
    fn test_a_new_phase_on_the_quote_leg_holds_the_composite() {
        let env = setup();
        let (eth, eth_feed) = usd_asset(env, 3000 * ONE);
        set_guard(env, eth, 0, pct(10));
        eth_feed.start_phase(3000 * ONE, START_TIME - 900);
        let wsteth = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio = deploy_feed(120_000_000); // 1.2 ETH
        ratio.set_updated_at(START_TIME - 1000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                wsteth,
                ChainlinkConfig {
                    feed: ratio.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset: eth,
                },
            );
        set_guard(env, wsteth, 0, pct(5));
        let check = env.guard.price_check(wsteth);
        assert!(check.confirmed && check.has_history, "fixture: nothing has moved");

        eth_feed.start_phase(3900 * ONE, START_TIME);
        let check = env.guard.price_check(wsteth);
        assert!(!check.confirmed, "a new ETH phase must hold wstETH too");
        // the ratio leg has a history, the ETH leg does not
        assert!(!check.has_history, "one leg without history must show");

        start_cheat_block_timestamp_global(START_TIME + HOLD);
        assert!(env.guard.price_check(wsteth).confirmed, "the hold must end one hold after the first round");
    }

    /// With its jump check off an asset's feed is not read at all, so a phase start holds nothing.
    #[test]
    fn test_a_new_phase_does_not_hold_with_the_jump_check_off() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        feed.start_phase(100 * ONE, START_TIME - 900);
        feed.start_phase(130 * ONE, START_TIME);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history, "an unconfigured asset must pass");

        // the deviation check alone does not switch the jump check on
        set_guard(env, asset, pct(5), 0);
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history, "a jump check that is off must not hold");

        set_guard(env, asset, 0, pct(10));
        assert!(!env.guard.price_check(asset).confirmed, "fixture: with the check on, the phase start holds");
    }

    /// A composite Chainlink route is checked on its quote leg too, under the quote asset's own config.
    #[test]
    fn test_a_jump_on_the_quote_leg_holds_the_composite() {
        let env = setup();
        let (eth, eth_feed) = usd_asset(env, 3000 * ONE);
        set_guard(env, eth, 0, pct(10));
        // a wstETH-like asset quoted in ETH, with no guard config of its own
        let wsteth = deploy_asset_with_decimals(alice(), 18).contract_address;
        let ratio = deploy_feed(120_000_000); // 1.2 ETH
        ratio.set_updated_at(START_TIME - 1000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                wsteth,
                ChainlinkConfig {
                    feed: ratio.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset: eth,
                },
            );
        assert!(env.guard.price_check(wsteth).confirmed, "fixture: nothing has moved");

        eth_feed.push_round(1500 * ONE, START_TIME);
        let check = env.guard.price_check(wsteth);
        assert!(!check.confirmed && check.jump == 50 * PERCENT, "an ETH halving must hold wstETH too");

        // and the asset's own leg, under its own config
        start_cheat_block_timestamp_global(START_TIME + HOLD);
        assert!(env.guard.price_check(wsteth).confirmed, "fixture: the ETH hold has ended");
        set_guard(env, wsteth, 0, pct(5));
        ratio.push_round(60_000_000, START_TIME + HOLD);
        assert!(!env.guard.price_check(wsteth).confirmed, "a ratio halving must hold");
    }

    /// A `Scaled` route moves with its base leg, so the base leg's feed is checked under the base
    /// asset's config.
    #[test]
    fn test_a_jump_on_the_base_leg_holds_the_scaled_asset() {
        let env = setup();
        let (strk, strk_feed) = usd_asset(env, ONE);
        set_guard(env, strk, 0, pct(20));
        let wrapper = IMockERC4626Dispatcher {
            contract_address: deploy_with_args("MockERC4626", array![strk.into(), 18, 1_100_000_000_000_000_000, 0]),
        };
        let xstrk = wrapper.contract_address;
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_scaled_asset(
                xstrk,
                ScaledConfig {
                    base_asset: strk,
                    wrapper: xstrk,
                    share_decimals: 0,
                    underlying_decimals: 0,
                    ref_rate: 0,
                    ref_timestamp: 0,
                    max_growth_per_second: 1_000_000_000_000,
                    min_rate_ratio: 990_000_000_000_000_000,
                    max_rate: 2 * SCALE.try_into().unwrap(),
                    anchor_headroom: 0,
                },
            );
        assert!(env.guard.price_check(xstrk).confirmed, "fixture: nothing has moved");

        strk_feed.push_round(70_000_000, START_TIME); // -30%
        let check = env.guard.price_check(xstrk);
        assert!(!check.confirmed && check.has_history, "a STRK drop past its bound must hold xSTRK");
    }

    /// A composite Chainlink asset: a ratio feed at `ratio` quoted in `quote_asset`, with no guard
    /// config and no reference of its own.
    fn composite_asset(
        env: Env, quote_asset: ContractAddress, ratio: u128,
    ) -> (ContractAddress, IMockChainlinkFeedDispatcher) {
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        let feed = deploy_feed(ratio);
        feed.set_updated_at(START_TIME - 1000);
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_chainlink_asset(
                asset,
                ChainlinkConfig { feed: feed.contract_address, feed_decimals: 0, max_staleness: 3600, quote_asset },
            );
        (asset, feed)
    }

    /// A composite is priced off its quote leg, so a leg price that the leg's own deviation check
    /// rejects holds the composite too — even a composite with no reference of its own, which a pair
    /// not listing the leg would otherwise confirm.
    #[test]
    fn test_a_deviation_on_the_quote_leg_holds_the_composite() {
        let env = setup();
        // the leg routes at $120 against a reference of $100: past its 10% bound
        let (quote, _) = usd_asset(env, 120 * ONE);
        set_guard(env, quote, pct(10), 0);
        set_reference(env, quote, 'QUOTE/USD', 100 * SCALE);
        // 2 of the leg per unit
        let (composite, _) = composite_asset(env, quote, 2 * ONE);

        assert!(!env.guard.price_check(quote).confirmed, "fixture: the leg's own check must hold");
        let check = env.guard.price_check(composite);
        assert!(!check.confirmed, "a leg past its deviation bound must hold the composite");
        assert!(check.deviation == 0 && !check.has_reference, "the composite itself measured nothing");
        // the guard never reprices: the composite still reads the leg price that was not confirmed
        let price = env.price_oracle.price(composite);
        assert!(price.is_valid && price.value == 240 * SCALE, "the guard must not move or invalidate the price");

        // once the leg's reference agrees with its routed price, both are confirmed
        set_reference(env, quote, 'QUOTE/USD', 120 * SCALE);
        assert!(env.guard.price_check(quote).confirmed, "fixture: the leg is confirmed again");
        assert!(env.guard.price_check(composite).confirmed, "a confirmed leg must release the composite");
    }

    /// The same for a `Scaled` route and its base leg.
    #[test]
    fn test_a_deviation_on_the_base_leg_holds_the_scaled_asset() {
        let env = setup();
        let (base, _) = usd_asset(env, 120 * ONE);
        set_guard(env, base, pct(10), 0);
        set_reference(env, base, 'BASE/USD', 100 * SCALE);
        let wrapper = IMockERC4626Dispatcher {
            contract_address: deploy_with_args("MockERC4626", array![base.into(), 18, 1_100_000_000_000_000_000, 0]),
        };
        let scaled = wrapper.contract_address;
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_scaled_asset(
                scaled,
                ScaledConfig {
                    base_asset: base,
                    wrapper: scaled,
                    share_decimals: 0,
                    underlying_decimals: 0,
                    ref_rate: 0,
                    ref_timestamp: 0,
                    max_growth_per_second: 1_000_000_000_000,
                    min_rate_ratio: 990_000_000_000_000_000,
                    max_rate: 2 * SCALE.try_into().unwrap(),
                    anchor_headroom: 0,
                },
            );
        assert!(env.price_oracle.price(scaled).is_valid, "fixture: the scaled price must be valid");

        assert!(!env.guard.price_check(base).confirmed, "fixture: the base leg's own check must hold");
        let check = env.guard.price_check(scaled);
        assert!(!check.confirmed, "a base leg past its deviation bound must hold the scaled asset");
        assert!(check.deviation == 0 && !check.has_reference, "the scaled asset itself measured nothing");

        set_reference(env, base, 'BASE/USD', 120 * SCALE);
        assert!(env.guard.price_check(scaled).confirmed, "a confirmed base leg must release the scaled asset");
    }

    /// The leg's bound applies whatever the composite's own check says: a composite whose own
    /// reference sits within its own, looser bound is still held while the leg is past its tighter
    /// one. The reported deviation stays the composite's own measurement.
    #[test]
    fn test_the_leg_bound_holds_a_composite_within_its_own_bound() {
        let env = setup();
        let (quote, _) = usd_asset(env, 120 * ONE);
        set_guard(env, quote, pct(10), 0);
        set_reference(env, quote, 'QUOTE/USD', 100 * SCALE);
        // routed at 2 x $120 = $240, its own reference 5% above that, under a 20% bound
        let (composite, _) = composite_asset(env, quote, 2 * ONE);
        set_guard(env, composite, pct(20), 0);
        set_reference(env, composite, 'COMPOSITE/USD', 252 * SCALE);

        let check = env.guard.price_check(composite);
        assert!(check.has_reference && check.deviation == 5 * PERCENT, "the reported deviation must be its own");
        assert!(!check.confirmed, "the leg's tighter bound must hold the composite");

        // the leg's bound, not the composite's, is what holds it
        set_guard(env, quote, pct(50), 0);
        let check = env.guard.price_check(composite);
        assert!(check.confirmed && check.deviation == 5 * PERCENT, "a leg within its bound must release it");
    }

    /// A leg's reference that is unset, stale or short of its sources measures nothing and passes, as
    /// it does for the leg itself: a broken reference must not hold a composite by going dark.
    #[test]
    fn test_a_leg_reference_that_measures_nothing_passes_the_composite() {
        let env = setup();
        let (quote, _) = usd_asset(env, 120 * ONE);
        set_guard(env, quote, pct(10), 0);
        let (composite, _) = composite_asset(env, quote, 2 * ONE);

        assert!(env.guard.price_check(composite).confirmed, "an unset leg reference must pass");

        set_reference(env, quote, 'QUOTE/USD', 100 * SCALE);
        assert!(!env.guard.price_check(composite).confirmed, "fixture: a live divergent leg reference holds");

        env.pragma.set_last_updated_timestamp('QUOTE/USD', START_TIME - 3601);
        assert!(env.guard.price_check(composite).confirmed, "a stale leg reference must pass");

        env.pragma.set_last_updated_timestamp('QUOTE/USD', 0);
        assert!(!env.guard.price_check(composite).confirmed, "fixture: the leg reference is fresh again");

        // one source where the reference config asks for two
        env.pragma.set_num_sources_aggregated('QUOTE/USD', 1);
        assert!(env.guard.price_check(composite).confirmed, "a leg reference short of its sources must pass");
    }

    /// A zero `max_deviation` on the leg switches the leg's check off for its composites too.
    #[test]
    fn test_a_leg_with_its_deviation_check_off_passes_the_composite() {
        let env = setup();
        let (quote, _) = usd_asset(env, 120 * ONE);
        set_reference(env, quote, 'QUOTE/USD', 50 * SCALE);
        let (composite, _) = composite_asset(env, quote, 2 * ONE);

        set_guard(env, quote, pct(10), 0);
        assert!(!env.guard.price_check(composite).confirmed, "fixture: with the leg's check on it holds");

        set_guard(env, quote, 0, 0);
        assert!(env.guard.price_check(composite).confirmed, "a leg with its check off must pass");
    }

    #[test]
    fn test_a_leg_within_its_deviation_bound_confirms_the_composite() {
        let env = setup();
        // the leg's reference is 1% above its routed $100, under a 10% bound
        let (quote, _) = usd_asset(env, 100 * ONE);
        set_guard(env, quote, pct(10), 0);
        set_reference(env, quote, 'QUOTE/USD', 101 * SCALE);
        let (composite, _) = composite_asset(env, quote, 2 * ONE);

        assert!(env.guard.price_check(quote).confirmed, "fixture: the leg is within its bound");
        assert!(env.guard.price_check(composite).confirmed, "a leg within its bound must confirm the composite");
    }

    /// `setup_market` with a composite collateral: a ratio feed at 1.0 over a leg at $1 that is not
    /// listed in the pool. The leg has a 10% deviation bound and a matching reference; the composite
    /// has no guard config and no reference of its own.
    /// # Returns
    /// * the market, the leg and the leg's feed
    fn setup_composite_market() -> (Market, ContractAddress, IMockChainlinkFeedDispatcher) {
        let env = setup();
        let (leg, leg_feed) = usd_asset(env, ONE);
        set_guard(env, leg, pct(10), 0);
        set_reference(env, leg, 'LEG/USD', SCALE);
        let (collateral, collateral_feed) = composite_asset(env, leg, ONE);
        let (debt, debt_feed) = usd_asset(env, ONE);
        debt_feed.set_updated_at(START_TIME);
        set_guard(env, debt, pct(2), pct(5));
        set_reference(env, debt, 'DEBT/USD', SCALE);

        let pool_address = deploy_with_args(
            "Pool", array!['PoolName', owner().into(), curator().into(), env.oracle.contract_address.into()],
        );
        let pool = IPoolDispatcher { contract_address: pool_address };

        let collateral_token = IERC20Dispatcher { contract_address: collateral };
        let debt_token = IERC20Dispatcher { contract_address: debt };
        cheat_caller_address(collateral, alice(), CheatSpan::TargetCalls(1));
        collateral_token.transfer(curator(), 10 * SCALE);
        cheat_caller_address(debt, alice(), CheatSpan::TargetCalls(1));
        debt_token.transfer(curator(), 50 * SCALE);
        for account in array![alice(), curator()] {
            cheat_caller_address(collateral, account, CheatSpan::TargetCalls(1));
            collateral_token.approve(pool_address, 100 * SCALE);
            cheat_caller_address(debt, account, CheatSpan::TargetCalls(1));
            debt_token.approve(pool_address, 100 * SCALE);
        }

        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(collateral), interest_rate_config());
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(debt), interest_rate_config());
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool
            .set_pair_config(
                collateral,
                debt,
                PairConfig { max_ltv: (80 * PERCENT).try_into().unwrap(), liquidation_factor: 0, debt_cap: 0 },
            );

        // the curator lends 20 of the debt asset, alice borrows 7 against 10 (70% LTV)
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: debt,
                    debt_asset: collateral,
                    user: curator(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (20 * SCALE).into() },
                    debt: Default::default(),
                },
            );
        cheat_caller_address(pool_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: collateral,
                    debt_asset: debt,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (10 * SCALE).into() },
                    debt: Amount { denomination: AmountDenomination::Assets, value: (7 * SCALE).into() },
                },
            );
        let (solvent, _, _) = pool.check_collateralization(collateral, debt, alice());
        assert!(solvent, "fixture: the position must start out solvent");

        let market = Market {
            env,
            pool,
            safe_pool: IPoolSafeDispatcher { contract_address: pool_address },
            collateral,
            debt,
            collateral_feed,
        };
        (market, leg, leg_feed)
    }

    /// Through the real pool, on a pair that lists the composite but not its leg: the pool only asks
    /// about the composite and the debt asset, and the leg's deviation check still holds the
    /// liquidation. What lowers the position's risk is not held.
    #[test]
    fn test_the_guard_holds_a_liquidation_on_a_leg_deviation() {
        let (market, leg, leg_feed) = setup_composite_market();
        enable_guard(market);
        // the leg's feed halves while its reference stays at $1, and the collateral halves with it
        leg_feed.push_round(ONE / 2, START_TIME + 100);
        start_cheat_block_timestamp_global(START_TIME + 110);
        let (solvent, _, _) = market.pool.check_collateralization(market.collateral, market.debt, alice());
        assert!(!solvent, "fixture: at half price the position reads as underwater");
        assert!(!market.env.guard.price_check(leg).confirmed, "fixture: the leg's own check must hold");
        assert!(market.env.guard.price_check(market.debt).confirmed, "fixture: the debt asset is confirmed");

        assert_reverts_with(try_liquidate(market), "price-unconfirmed");

        // alice adds collateral and repays — both lower her risk
        assert!(alice_modifies(market, 1, 0).is_ok(), "a deposit must never be held");
        assert!(alice_modifies(market, 0, -1).is_ok(), "a repayment must never be held");

        // once the leg's reference corroborates the fall, the same liquidation goes through
        set_reference(market.env, leg, 'LEG/USD', SCALE / 2);
        assert!(try_liquidate(market).is_ok(), "a corroborated leg price must be liquidatable");
    }

    #[test]
    fn test_a_pragma_route_has_no_jump_check() {
        let env = setup();
        let asset = deploy_asset_with_decimals(alice(), 18).contract_address;
        env.pragma.set_price('ASSET/USD', SCALE.try_into().unwrap());
        cheat_caller_address(env.oracle.contract_address, manager(), CheatSpan::TargetCalls(1));
        env
            .oracle
            .add_pragma_asset(
                asset,
                OracleConfig {
                    pragma_key: 'ASSET/USD',
                    timeout: 3600,
                    number_of_sources: 2,
                    start_time_offset: 0,
                    time_window: 0,
                    aggregation_mode: AggregationMode::Median,
                },
            );
        set_guard(env, asset, 0, pct(10));
        let check = env.guard.price_check(asset);
        assert!(check.confirmed && !check.has_history && check.jump == 0, "a Pragma route has no feed history");
    }

    #[test]
    fn test_price_check_never_changes_the_price() {
        let env = setup();
        let (asset, feed) = usd_asset(env, 100 * ONE);
        set_guard(env, asset, pct(3), pct(10));
        set_reference(env, asset, 'REF/USD', 100 * SCALE);
        feed.push_round(50 * ONE, START_TIME);
        assert!(!env.guard.price_check(asset).confirmed, "fixture: the guard must hold");
        let price = env.price_oracle.price(asset);
        assert!(price.is_valid && price.value == 50 * SCALE, "the guard must not move or invalidate the price");
    }

    // ------------------------------------------------------------------------------------------
    // Through the real pool
    // ------------------------------------------------------------------------------------------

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

    #[derive(Copy, Drop)]
    struct Market {
        env: Env,
        pool: IPoolDispatcher,
        safe_pool: IPoolSafeDispatcher,
        collateral: ContractAddress,
        debt: ContractAddress,
        collateral_feed: IMockChainlinkFeedDispatcher,
    }

    /// Collateral and debt both at $1 on their own Chainlink feeds, references matching, an 80% LTV
    /// pair, 20 debt supplied by the curator and alice borrowing 7 against 10 collateral (70% LTV).
    /// The guard is configured on the router but left off on the pool.
    fn setup_market() -> Market {
        let env = setup();
        let (collateral, collateral_feed) = usd_asset(env, ONE);
        let (debt, debt_feed) = usd_asset(env, ONE);
        // the debt feed stays current, as a stablecoin feed is
        debt_feed.set_updated_at(START_TIME);
        set_guard(env, collateral, pct(3), pct(10));
        set_guard(env, debt, pct(2), pct(5));
        set_reference(env, collateral, 'COLL/USD', SCALE);
        set_reference(env, debt, 'DEBT/USD', SCALE);

        let pool_address = deploy_with_args(
            "Pool", array!['PoolName', owner().into(), curator().into(), env.oracle.contract_address.into()],
        );
        let pool = IPoolDispatcher { contract_address: pool_address };

        let collateral_token = IERC20Dispatcher { contract_address: collateral };
        let debt_token = IERC20Dispatcher { contract_address: debt };
        cheat_caller_address(collateral, alice(), CheatSpan::TargetCalls(1));
        collateral_token.transfer(curator(), 10 * SCALE);
        cheat_caller_address(debt, alice(), CheatSpan::TargetCalls(1));
        debt_token.transfer(curator(), 50 * SCALE);
        for account in array![alice(), curator()] {
            cheat_caller_address(collateral, account, CheatSpan::TargetCalls(1));
            collateral_token.approve(pool_address, 100 * SCALE);
            cheat_caller_address(debt, account, CheatSpan::TargetCalls(1));
            debt_token.approve(pool_address, 100 * SCALE);
        }

        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(collateral), interest_rate_config());
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool.add_asset(asset_params(debt), interest_rate_config());
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool
            .set_pair_config(
                collateral,
                debt,
                PairConfig { max_ltv: (80 * PERCENT).try_into().unwrap(), liquidation_factor: 0, debt_cap: 0 },
            );

        // the curator lends the debt asset (a debt-free position)
        cheat_caller_address(pool_address, curator(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: debt,
                    debt_asset: collateral,
                    user: curator(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (20 * SCALE).into() },
                    debt: Default::default(),
                },
            );
        // alice borrows 7 against 10
        cheat_caller_address(pool_address, alice(), CheatSpan::TargetCalls(1));
        pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: collateral,
                    debt_asset: debt,
                    user: alice(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: (10 * SCALE).into() },
                    debt: Amount { denomination: AmountDenomination::Assets, value: (7 * SCALE).into() },
                },
            );
        let (solvent, _, _) = pool.check_collateralization(collateral, debt, alice());
        assert!(solvent, "fixture: the position must start out solvent");

        Market {
            env,
            pool,
            safe_pool: IPoolSafeDispatcher { contract_address: pool_address },
            collateral,
            debt,
            collateral_feed,
        }
    }

    fn enable_guard(market: Market) {
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        market.pool.set_price_guard(true);
    }

    fn liquidation(market: Market) -> LiquidatePositionParams {
        LiquidatePositionParams {
            collateral_asset: market.collateral,
            debt_asset: market.debt,
            user: alice(),
            min_collateral_to_receive: 0,
            debt_to_repay: 7 * SCALE,
        }
    }

    /// `tenths` of a whole unit, signed
    fn to_amount(tenths: i128) -> Amount {
        let is_negative = tenths < 0;
        let magnitude: u128 = if is_negative {
            (-tenths).try_into().unwrap()
        } else {
            tenths.try_into().unwrap()
        };
        let scaled: u256 = magnitude.into() * SCALE / 10;
        Amount { denomination: AmountDenomination::Assets, value: I257Trait::new(scaled, is_negative) }
    }

    fn alice_modifies(market: Market, collateral: i128, debt: i128) -> Result<(), Array<felt252>> {
        cheat_caller_address(market.pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        #[feature("safe_dispatcher")]
        let result = market
            .safe_pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: market.collateral,
                    debt_asset: market.debt,
                    user: alice(),
                    collateral: to_amount(collateral),
                    debt: to_amount(debt),
                },
            );
        match result {
            Result::Ok(_) => Result::Ok(()),
            Result::Err(panic_data) => Result::Err(panic_data),
        }
    }

    fn try_liquidate(market: Market) -> Result<(), Array<felt252>> {
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        #[feature("safe_dispatcher")]
        let result = market.safe_pool.liquidate_position(liquidation(market));
        match result {
            Result::Ok(_) => Result::Ok(()),
            Result::Err(panic_data) => Result::Err(panic_data),
        }
    }

    #[test]
    fn test_the_pool_guard_is_off_by_default_and_curator_set() {
        let market = setup_market();
        assert!(!market.pool.price_guard(), "the guard must start off");

        cheat_caller_address(market.pool.contract_address, alice(), CheatSpan::TargetCalls(1));
        #[feature("safe_dispatcher")]
        let result = market.safe_pool.set_price_guard(true);
        assert_reverts_with(result, "caller-not-curator");

        enable_guard(market);
        assert!(market.pool.price_guard(), "the guard must be on");
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        market.pool.set_price_guard(false);
        assert!(!market.pool.price_guard(), "the guard must be off again");
    }

    /// Enabling the guard on an oracle without `price_check` — or repointing a guarded pool at one —
    /// would leave every guarded action reverting, so both are refused.
    #[test]
    fn test_the_pool_guard_needs_an_oracle_that_answers_price_check() {
        let market = setup_market();
        // an oracle answering `price` but not `price_check`
        let legacy = deploy_contract("MockPragmaOracle");

        enable_guard(market);
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        #[feature("safe_dispatcher")]
        let result = market.safe_pool.set_oracle(legacy);
        assert_reverts_with(result, "oracle-without-price-check");

        // switching the guard off first is the way back to such an oracle
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        market.pool.set_price_guard(false);
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        market.pool.set_oracle(legacy);
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        #[feature("safe_dispatcher")]
        let result = market.safe_pool.set_price_guard(true);
        assert_reverts_with(result, "oracle-without-price-check");
    }

    /// Today's behaviour, and the September 4 shape: with the guard off, a halved collateral price is
    /// liquidated at once.
    #[test]
    fn test_without_the_guard_a_bad_price_is_liquidated_at_once() {
        let market = setup_market();
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        start_cheat_block_timestamp_global(START_TIME + 110);
        let (solvent, _, _) = market.pool.check_collateralization(market.collateral, market.debt, alice());
        assert!(!solvent, "fixture: at half price the position reads as underwater");
        assert!(try_liquidate(market).is_ok(), "without the guard the liquidation must go through");
    }

    #[test]
    fn test_the_guard_holds_a_liquidation_on_a_jump() {
        let market = setup_market();
        enable_guard(market);
        // the reference off, so only the jump check is in play
        set_guard(market.env, market.collateral, 0, pct(10));
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        start_cheat_block_timestamp_global(START_TIME + 110);
        assert_reverts_with(try_liquidate(market), "price-unconfirmed");
    }

    #[test]
    fn test_the_guard_holds_a_liquidation_on_a_deviation() {
        let market = setup_market();
        enable_guard(market);
        // the jump check off, so only the reference is in play
        set_guard(market.env, market.collateral, pct(3), 0);
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        start_cheat_block_timestamp_global(START_TIME + 110);
        assert_reverts_with(try_liquidate(market), "price-unconfirmed");
    }

    /// The guard also covers the debt side of the pair.
    #[test]
    fn test_the_guard_holds_a_liquidation_on_the_debt_price() {
        let market = setup_market();
        enable_guard(market);
        // the debt asset's reference reads 10% off: past its 2% bound
        set_reference(market.env, market.debt, 'DEBT/USD', SCALE * 11 / 10);
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        set_guard(market.env, market.collateral, 0, 0);
        start_cheat_block_timestamp_global(START_TIME + 110);
        assert_reverts_with(try_liquidate(market), "price-unconfirmed");
    }

    /// The other direction of a bad price: an inflated collateral price must not be borrowed against,
    /// nor collateral withdrawn on it.
    #[test]
    fn test_the_guard_holds_borrows_and_collateral_withdrawals() {
        let market = setup_market();
        enable_guard(market);
        market.collateral_feed.push_round(2 * ONE, START_TIME + 100); // doubles
        start_cheat_block_timestamp_global(START_TIME + 110);

        // borrow 0.1 more
        assert_reverts_with(alice_modifies(market, 0, 1), "price-unconfirmed");
        // withdraw 0.1 collateral
        assert_reverts_with(alice_modifies(market, -1, 0), "price-unconfirmed");
    }

    #[test]
    fn test_the_guard_never_holds_deposits_repayments_or_debt_free_withdrawals() {
        let market = setup_market();
        enable_guard(market);
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        start_cheat_block_timestamp_global(START_TIME + 110);
        assert!(!market.env.guard.price_check(market.collateral).confirmed, "fixture: the guard must hold");

        // alice adds collateral and repays — both lower her risk
        assert!(alice_modifies(market, 10, 0).is_ok(), "a deposit must never be held");
        assert!(alice_modifies(market, 0, -10).is_ok(), "a repayment must never be held");

        // the lender withdraws from a debt-free position
        cheat_caller_address(market.pool.contract_address, curator(), CheatSpan::TargetCalls(1));
        market
            .pool
            .modify_position(
                ModifyPositionParams {
                    collateral_asset: market.debt,
                    debt_asset: market.collateral,
                    user: curator(),
                    collateral: Amount { denomination: AmountDenomination::Assets, value: I257Trait::new(SCALE, true) },
                    debt: Default::default(),
                },
            );
    }

    /// With the guard on and nothing wrong, the pool behaves as before: borrows and liquidations of a
    /// genuinely underwater position go through.
    #[test]
    fn test_the_guard_lets_a_settled_price_through() {
        let market = setup_market();
        enable_guard(market);
        assert!(alice_modifies(market, 0, 1).is_ok(), "a borrow at a confirmed price must go through");

        // a genuine fall that has stood for the hold, matched by the reference
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        set_reference(market.env, market.collateral, 'COLL/USD', SCALE / 2);
        start_cheat_block_timestamp_global(START_TIME + 100 + HOLD);
        assert!(try_liquidate(market).is_ok(), "a settled, corroborated price must be liquidatable");
    }

    /// The September 4 replay: the collateral price halves for about two minutes and then recovers.
    /// Without the guard the position is liquidated in the bad window (see above); with it, every
    /// attempt is held, and once the price is back the position is simply healthy.
    #[test]
    fn test_september_4_replay() {
        let market = setup_market();
        enable_guard(market);

        // 04:07:52 — the bad price lands
        market.collateral_feed.push_round(ONE / 2, START_TIME + 100);
        // 04:08:18 to 04:10:07 — the window in which the 47 liquidations went through
        let mut t = START_TIME + 125;
        while t <= START_TIME + 215 {
            start_cheat_block_timestamp_global(t);
            let (solvent, _, _) = market.pool.check_collateralization(market.collateral, market.debt, alice());
            assert!(!solvent, "fixture: during the window the position reads as underwater");
            assert_reverts_with(try_liquidate(market), "price-unconfirmed");
            t += 30;
        }

        // the price recovers about two minutes later
        market.collateral_feed.push_round(ONE, START_TIME + 220);
        start_cheat_block_timestamp_global(START_TIME + 230);
        let (solvent, _, _) = market.pool.check_collateralization(market.collateral, market.debt, alice());
        assert!(solvent, "after the recovery the position is healthy again");

        // once the hold is over, the liquidation fails for the right reason: there is nothing to liquidate
        start_cheat_block_timestamp_global(START_TIME + 220 + HOLD);
        assert_reverts_with(try_liquidate(market), "not-undercollateralized");
        let (solvent, _, _) = market.pool.check_collateralization(market.collateral, market.debt, alice());
        assert!(solvent, "the position survives the incident");
    }
}
