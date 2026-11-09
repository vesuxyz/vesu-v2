/// Round data as returned by the Chainlink aggregator proxies deployed on Starknet.
/// The field order is part of the ABI — see `OracleV2` for how a mismatch is handled: the
/// deserialization fails and the price is reported invalid rather than reverting.
#[derive(Copy, Drop, Serde, PartialEq)]
pub struct Round {
    pub round_id: felt252,
    pub answer: u128,
    pub block_num: u64,
    pub started_at: u64,
    pub updated_at: u64,
}

#[starknet::interface]
pub trait IChainlinkAggregator<TContractState> {
    fn latest_round_data(self: @TContractState) -> Round;
    /// A past round. On the Starknet proxies round ids are sequential within a phase (the phase sits
    /// in the bits from 128 up), so the round before `id` is `id - 1`; the first round of a phase has
    /// no readable predecessor through the proxy.
    fn round_data(self: @TContractState, round_id: felt252) -> Round;
    fn decimals(self: @TContractState) -> u8;
}
